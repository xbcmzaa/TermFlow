//! RDPDR 映射盘：集成上游 nix 后端，并在 Rust 层提供只读包装。
//!
//! 只读不是 UI 状态的假象：创建请求会被改写为只读打开；写、删、改、
//! 锁与文件系统控制请求直接返回 `STATUS_ACCESS_DENIED`。

use ironrdp::core::impl_as_any;
use ironrdp::pdu::PduResult;
use ironrdp::rdpdr::backend::RdpdrBackend;
use ironrdp::rdpdr::pdu::efs::{
    AnyIoCtlCode, ClientDriveLockControlResponse, ClientDriveSetInformationResponse,
    ClientDriveSetSecurityResponse, CreateDisposition, CreateOptions, DecodedDeviceControlRequest,
    DesiredAccess, DeviceControlResponse, DeviceCreateResponse, DeviceFlushBuffersResponse,
    DeviceIoResponse, DeviceWriteResponse, Information, NtStatus, ServerDeviceAnnounceResponse,
    ServerDriveIoRequest,
};
use ironrdp::rdpdr::pdu::RdpdrPdu;
use ironrdp::rdpdr::Rdpdr;
use ironrdp::svc::SvcMessage;
use ironrdp_rdpdr_native::backend::NixRdpdrBackend;
use std::collections::HashMap;
use std::path::PathBuf;

use crate::session::Shared;

/// 只读允许的访问位（读/遍历/读属性/读 ACL/同步）。
const READ_ONLY_ACCESS: DesiredAccess = DesiredAccess::from_bits_truncate(
    DesiredAccess::FILE_READ_DATA_OR_FILE_LIST_DIRECTORY.bits()
        | DesiredAccess::FILE_READ_EA.bits()
        | DesiredAccess::FILE_READ_ATTRIBUTES.bits()
        | DesiredAccess::READ_CONTROL.bits()
        | DesiredAccess::SYNCHRONIZE.bits()
        | DesiredAccess::FILE_TRAVERSE.bits(),
);

/// 只读包装：不改上游文件系统逻辑，只裁剪/拒绝会修改磁盘的请求。
#[derive(Debug)]
pub struct ReadOnlyRdpdrBackend {
    inner: NixRdpdrBackend,
}

impl_as_any!(ReadOnlyRdpdrBackend);

impl ReadOnlyRdpdrBackend {
    pub fn new(inner: NixRdpdrBackend) -> Self {
        Self { inner }
    }
}

fn denied_response(request: ServerDriveIoRequest) -> PduResult<Vec<SvcMessage>> {
    let pdu = match request {
        ServerDriveIoRequest::ServerCreateDriveRequest(req) => {
            RdpdrPdu::DeviceCreateResponse(DeviceCreateResponse {
                device_io_reply: DeviceIoResponse::new(
                    req.device_io_request,
                    NtStatus::ACCESS_DENIED,
                ),
                file_id: 0,
                information: Information::empty(),
            })
        }
        ServerDriveIoRequest::DeviceWriteRequest(req) => {
            RdpdrPdu::DeviceWriteResponse(DeviceWriteResponse {
                device_io_reply: DeviceIoResponse::new(
                    req.device_io_request,
                    NtStatus::ACCESS_DENIED,
                ),
                length: 0,
            })
        }
        ServerDriveIoRequest::DeviceFlushBuffersRequest(req) => {
            RdpdrPdu::DeviceFlushBuffersResponse(DeviceFlushBuffersResponse {
                device_io_response: DeviceIoResponse::new(
                    req.device_io_request,
                    NtStatus::ACCESS_DENIED,
                ),
            })
        }
        ServerDriveIoRequest::ServerDriveSetInformationRequest(req) => {
            RdpdrPdu::ClientDriveSetInformationResponse(
                ClientDriveSetInformationResponse::new(&req, NtStatus::ACCESS_DENIED)
                    .map_err(|error| ironrdp::pdu::encode_err!(error))?,
            )
        }
        ServerDriveIoRequest::ServerDriveSetSecurityRequest(req) => {
            RdpdrPdu::ClientDriveSetSecurityResponse(
                ClientDriveSetSecurityResponse::new(&req, NtStatus::ACCESS_DENIED)
                    .map_err(|error| ironrdp::pdu::encode_err!(error))?,
            )
        }
        ServerDriveIoRequest::ServerDriveLockControlRequest(req) => {
            RdpdrPdu::ClientDriveLockControlResponse(ClientDriveLockControlResponse::new(
                req.device_io_request,
                NtStatus::ACCESS_DENIED,
            ))
        }
        ServerDriveIoRequest::DeviceControlRequest(req) => {
            RdpdrPdu::DeviceControlResponse(DeviceControlResponse {
                device_io_reply: DeviceIoResponse::new(req.header, NtStatus::ACCESS_DENIED),
                output_buffer: None,
            })
        }
        _other => {
            // 理论上不会走到这里：调用方已按只读规则分流。
            return Err(ironrdp::pdu::pdu_other_err!(
                "unexpected read-only RDPDR request"
            ));
        }
    };
    Ok(vec![SvcMessage::from(pdu)])
}

/// 只读模式下把创建请求裁剪为只读打开，避免 Explorer 因写权限被拒而打不开文件。
fn downgrade_create(
    request: ServerDriveIoRequest,
) -> ServerDriveIoRequest {
    let ServerDriveIoRequest::ServerCreateDriveRequest(mut req) = request else {
        return request;
    };
    req.desired_access &= READ_ONLY_ACCESS;
    req.allocation_size = 0;
    req.create_disposition = CreateDisposition::FILE_OPEN;
    req.create_options.remove(CreateOptions::FILE_DELETE_ON_CLOSE);
    ServerDriveIoRequest::ServerCreateDriveRequest(req)
}

impl RdpdrBackend for ReadOnlyRdpdrBackend {
    fn supports_drive_security(&self) -> bool {
        self.inner.supports_drive_security()
    }

    fn reset(&mut self) -> PduResult<()> {
        self.inner.reset()
    }

    fn restore_drive(&mut self, device_id: u32) -> PduResult<()> {
        self.inner.restore_drive(device_id)
    }

    fn add_drive(&mut self, device_id: u32) -> PduResult<()> {
        self.inner.add_drive(device_id)
    }

    fn remove_drive(&mut self, device_id: u32) -> PduResult<Vec<SvcMessage>> {
        self.inner.remove_drive(device_id)
    }

    fn handle_server_device_announce_response(
        &mut self,
        pdu: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        self.inner.handle_server_device_announce_response(pdu)
    }

    fn handle_scard_call(
        &mut self,
        req: ironrdp::rdpdr::pdu::efs::DeviceControlRequest<
            ironrdp::rdpdr::pdu::esc::ScardIoCtlCode,
        >,
        call: ironrdp::rdpdr::pdu::esc::ScardCall,
    ) -> PduResult<Vec<SvcMessage>> {
        self.inner.handle_scard_call(req, call)
    }

    fn handle_drive_io_request(
        &mut self,
        req: ServerDriveIoRequest,
    ) -> PduResult<Vec<SvcMessage>> {
        match req {
            ServerDriveIoRequest::DeviceReadRequest(_)
            | ServerDriveIoRequest::DeviceCloseRequest(_)
            | ServerDriveIoRequest::ServerDriveQueryInformationRequest(_)
            | ServerDriveIoRequest::ServerDriveQueryDirectoryRequest(_)
            | ServerDriveIoRequest::ServerDriveNotifyChangeDirectoryRequest(_)
            | ServerDriveIoRequest::ServerDriveQueryVolumeInformationRequest(_)
            | ServerDriveIoRequest::ServerDriveQuerySecurityRequest(_) => {
                self.inner.handle_drive_io_request(req)
            }
            ServerDriveIoRequest::ServerCreateDriveRequest(_) => {
                let downgraded = downgrade_create(req);
                self.inner.handle_drive_io_request(downgraded)
            }
            ServerDriveIoRequest::DeviceWriteRequest(_)
            | ServerDriveIoRequest::DeviceFlushBuffersRequest(_)
            | ServerDriveIoRequest::ServerDriveSetInformationRequest(_)
            | ServerDriveIoRequest::ServerDriveSetSecurityRequest(_)
            | ServerDriveIoRequest::ServerDriveLockControlRequest(_)
            | ServerDriveIoRequest::DeviceControlRequest(_) => denied_response(req),
        }
    }

    fn handle_drive_device_control(
        &mut self,
        req: DecodedDeviceControlRequest<AnyIoCtlCode>,
    ) -> PduResult<Vec<SvcMessage>> {
        denied_response(ServerDriveIoRequest::DeviceControlRequest(req.request))
    }

    fn poll_deferred_messages(&mut self) -> PduResult<Vec<SvcMessage>> {
        self.inner.poll_deferred_messages()
    }

    fn handle_user_logged_on(&mut self, rdpdr: &mut Rdpdr) -> PduResult<Vec<SvcMessage>> {
        self.inner.handle_user_logged_on(rdpdr)
    }
}

/// 会话运行期驱动器增删命令（主线程入队，会话线程消费）。
#[derive(Debug)]
pub enum DriveCommand {
    Add {
        device_id: u32,
        path: PathBuf,
        name: String,
        read_only: bool,
    },
    Remove {
        device_id: u32,
    },
}

/// 多目录 RDPDR 后端：按 `device_id` 把 IRP 路由到各自的文件系统后端。
///
/// 上游 macOS `NixRdpdrBackend` 每个实例只绑定一个目录，且未实现动态增删；
/// 这里为每个目录建一个实例，并由本后端实现 `add_drive/remove_drive`，
/// 从而支持会话运行中挂载/卸载（与 Netcatty 的 WasmDriveBackend 同一思路）。
#[derive(Default)]
pub struct MultiDriveBackend {
    drives: HashMap<u32, DriveEntry>,
}

struct DriveEntry {
    backend: Box<dyn RdpdrBackend>,
}

impl_as_any!(MultiDriveBackend);

impl std::fmt::Debug for MultiDriveBackend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("MultiDriveBackend")
            .field("device_ids", &self.drives.keys().collect::<Vec<_>>())
            .finish()
    }
}

impl MultiDriveBackend {
    pub fn new() -> Self {
        Self::default()
    }

    /// 为新 device_id 准备文件系统后端（必须在 `Rdpdr::add_dynamic_drive` 前调用）。
    pub fn prepare_drive(&mut self, device_id: u32, path: PathBuf, read_only: bool) {
        let inner = NixRdpdrBackend::new(path.to_string_lossy().into_owned());
        let backend: Box<dyn RdpdrBackend> = if read_only {
            Box::new(ReadOnlyRdpdrBackend::new(inner))
        } else {
            Box::new(inner)
        };
        self.drives.insert(device_id, DriveEntry { backend });
    }

    pub fn forget_drive(&mut self, device_id: u32) {
        self.drives.remove(&device_id);
    }
}

fn request_device_id(request: &ServerDriveIoRequest) -> u32 {
    match request {
        ServerDriveIoRequest::ServerCreateDriveRequest(req) => req.device_io_request.device_id,
        ServerDriveIoRequest::ServerDriveQueryInformationRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::DeviceCloseRequest(req) => req.device_io_request.device_id,
        ServerDriveIoRequest::ServerDriveQueryDirectoryRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::ServerDriveNotifyChangeDirectoryRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::ServerDriveQueryVolumeInformationRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::DeviceControlRequest(req) => req.header.device_id,
        ServerDriveIoRequest::DeviceReadRequest(req) => req.device_io_request.device_id,
        ServerDriveIoRequest::DeviceWriteRequest(req) => req.device_io_request.device_id,
        ServerDriveIoRequest::DeviceFlushBuffersRequest(req) => req.device_io_request.device_id,
        ServerDriveIoRequest::ServerDriveSetInformationRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::ServerDriveLockControlRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::ServerDriveQuerySecurityRequest(req) => {
            req.device_io_request.device_id
        }
        ServerDriveIoRequest::ServerDriveSetSecurityRequest(req) => {
            req.device_io_request.device_id
        }
    }
}

impl RdpdrBackend for MultiDriveBackend {
    fn supports_drive_security(&self) -> bool {
        self.drives
            .values()
            .all(|entry| entry.backend.supports_drive_security())
    }

    fn reset(&mut self) -> PduResult<()> {
        for entry in self.drives.values_mut() {
            entry.backend.reset()?;
        }
        Ok(())
    }

    fn restore_drive(&mut self, device_id: u32) -> PduResult<()> {
        match self.drives.get_mut(&device_id) {
            Some(entry) => entry.backend.restore_drive(device_id),
            None => Ok(()),
        }
    }

    fn add_drive(&mut self, device_id: u32) -> PduResult<()> {
        if self.drives.contains_key(&device_id) {
            Ok(())
        } else {
            Err(ironrdp::pdu::pdu_other_err!(
                "dynamic RDPDR drive was not prepared"
            ))
        }
    }

    fn remove_drive(&mut self, device_id: u32) -> PduResult<Vec<SvcMessage>> {
        self.drives.remove(&device_id);
        Ok(Vec::new())
    }

    fn handle_server_device_announce_response(
        &mut self,
        pdu: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        match self.drives.get_mut(&pdu.device_id) {
            Some(entry) => entry.backend.handle_server_device_announce_response(pdu),
            None => Ok(()),
        }
    }

    fn handle_scard_call(
        &mut self,
        _req: ironrdp::rdpdr::pdu::efs::DeviceControlRequest<
            ironrdp::rdpdr::pdu::esc::ScardIoCtlCode,
        >,
        _call: ironrdp::rdpdr::pdu::esc::ScardCall,
    ) -> PduResult<Vec<SvcMessage>> {
        Err(ironrdp::pdu::pdu_other_err!(
            "smart card redirection is not configured"
        ))
    }

    fn handle_drive_io_request(
        &mut self,
        req: ServerDriveIoRequest,
    ) -> PduResult<Vec<SvcMessage>> {
        let device_id = request_device_id(&req);
        match self.drives.get_mut(&device_id) {
            Some(entry) => entry.backend.handle_drive_io_request(req),
            None => Err(ironrdp::pdu::pdu_other_err!(
                "IRP for an unknown redirected drive"
            )),
        }
    }

    fn handle_drive_device_control(
        &mut self,
        req: DecodedDeviceControlRequest<AnyIoCtlCode>,
    ) -> PduResult<Vec<SvcMessage>> {
        let device_id = req.request.header.device_id;
        match self.drives.get_mut(&device_id) {
            Some(entry) => entry.backend.handle_drive_device_control(req),
            None => Err(ironrdp::pdu::pdu_other_err!(
                "device control for an unknown redirected drive"
            )),
        }
    }

    fn poll_deferred_messages(&mut self) -> PduResult<Vec<SvcMessage>> {
        let mut messages = Vec::new();
        for entry in self.drives.values_mut() {
            messages.extend(entry.backend.poll_deferred_messages()?);
        }
        Ok(messages)
    }

    fn handle_user_logged_on(&mut self, rdpdr: &mut Rdpdr) -> PduResult<Vec<SvcMessage>> {
        let mut messages = Vec::new();
        for entry in self.drives.values_mut() {
            messages.extend(entry.backend.handle_user_logged_on(rdpdr)?);
        }
        Ok(messages)
    }
}

/// 构造映射盘后端：始终返回多目录后端（无初始目录时也可运行中挂载）。
pub fn build_backend(shared: &Shared) -> Box<dyn RdpdrBackend> {
    let mut backend = MultiDriveBackend::new();
    if let Some(path) = shared.config.drive_path.as_ref() {
        backend.prepare_drive(1, path.clone(), shared.config.drive_read_only);
    }
    Box::new(backend)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multi_drive_backend_supports_runtime_add_and_remove() {
        let mut backend = MultiDriveBackend::new();
        backend.prepare_drive(10, std::env::temp_dir(), false);
        backend.add_drive(10).expect("prepared drive should be accepted");
        backend.remove_drive(10).expect("remove should succeed");
        assert!(backend.add_drive(10).is_err(), "removed drive must not be re-added implicitly");
    }

    #[test]
    fn multi_drive_backend_can_prepare_read_only_drive() {
        let mut backend = MultiDriveBackend::new();
        backend.prepare_drive(11, std::env::temp_dir(), true);
        backend.add_drive(11).expect("prepared read-only drive should be accepted");
        backend.remove_drive(11).expect("remove should succeed");
    }

    #[test]
    fn read_only_access_mask_drops_write_bits() {
        let requested = DesiredAccess::FILE_READ_DATA_OR_FILE_LIST_DIRECTORY
            | DesiredAccess::FILE_WRITE_DATA_OR_FILE_ADD_FILE
            | DesiredAccess::DELETE
            | DesiredAccess::GENERIC_WRITE
            | DesiredAccess::GENERIC_ALL;
        let masked = requested & READ_ONLY_ACCESS;
        assert!(masked.contains(DesiredAccess::FILE_READ_DATA_OR_FILE_LIST_DIRECTORY));
        assert!(!masked.intersects(
            DesiredAccess::FILE_WRITE_DATA_OR_FILE_ADD_FILE
                | DesiredAccess::DELETE
                | DesiredAccess::GENERIC_WRITE
                | DesiredAccess::GENERIC_ALL
        ));
    }
}
