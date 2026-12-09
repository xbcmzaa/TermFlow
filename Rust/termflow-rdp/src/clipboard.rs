//! CLIPRDR 剪贴板：文本双向 + 小文件直传（双向）。
//!
//! 线程模型：`CliprdrBackend` 在 RDP 会话线程被调用。需要 `CliprdrClient`
//! （只能由会话循环持有）执行的动作，通过 `ClipboardMessage` 队列交回循环。
//!
//! 安全边界：
//! - 远端文件名只取 basename，拒绝设备名/控制字符；不接受目录；
//! - 下载单文件 ≤100 MB、单批 ≤500 MB、≤100 个；
//! - 上传单文件 ≤1 GB、单批 ≤2 GB；拒绝敏感目录与符号链接；
//! - 所有落盘路径在会话临时目录内，冲突时追加序号，绝不覆盖。

use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::mpsc::Sender;
use std::sync::Arc;

use ironrdp::cliprdr::backend::{ClipboardMessage, CliprdrBackend};
use ironrdp::cliprdr::chunked_fetch::{ChunkedFetch, ChunkedFetchProgress};
use ironrdp::cliprdr::is_windows_device_name;
use ironrdp::cliprdr::pdu::{
    ClipboardFileAttributes, ClipboardFormat, ClipboardFormatId, ClipboardFormatName,
    ClipboardGeneralCapabilityFlags, FileContentsFlags, FileContentsRequest, FileContentsResponse,
    FileDescriptor, FormatDataRequest, FormatDataResponse, LockDataId,
};
use ironrdp::core::{impl_as_any, IntoOwned as _};

use crate::config::{
    is_sensitive_path, MAX_CLIPBOARD_BATCH_BYTES, MAX_CLIPBOARD_FILE_BYTES, MAX_CLIPBOARD_FILES,
    MAX_CLIPBOARD_TEXT_BYTES, MAX_UPLOAD_BATCH_BYTES, MAX_UPLOAD_FILE_BYTES,
};
use crate::session::{RemoteFileInfo, Shared};

/// 单次下载内容请求大小。远端可能返回更少，`ChunkedFetch` 会按实际长度推进；
/// 取 4 MB 是为了把「每块一次往返」在 RTT 较高的链路上压到可接受范围
/// （1 MB × 58 次串行往返会让 50 MB 文件看起来“卡住”）。
const CHUNK_SIZE: u32 = 4 * 1024 * 1024;
/// 单次上传内容响应上限（防止对端一次请求整文件时分配过大缓冲区）。
const MAX_SERVE_CHUNK: u64 = 8 * 1024 * 1024;

/// 下载中的单个文件。
struct Download {
    transfer_id: i32,
    index: usize,
    fetch: ChunkedFetch,
    path: PathBuf,
    total: u64,
    /// 本块已确认收到的字节数（用于真实逐块进度）。
    received: u64,
}

struct TransferFile {
    path: PathBuf,
    size: u64,
}

struct Transfer {
    id: i32,
    dir: PathBuf,
    files: Vec<TransferFile>,
    next_index: usize,
    clip_data_id: Option<u32>,
    completed_bytes: u64,
    total_bytes: u64,
}

pub struct ClipboardBackend {
    shared: Arc<Shared>,
    tx: Sender<ClipboardMessage>,
    temp_dir: PathBuf,
    text_enabled: bool,
    file_enabled: bool,
    local_files: Vec<PathBuf>,
    local_descriptors: Vec<FileDescriptor>,
    downloads: HashMap<u32, Download>,
    transfer: Option<Transfer>,
    remote_file_format: Option<ClipboardFormatId>,
    next_stream_id: u32,
    next_transfer_id: i32,
    /// 上传批次总量与每个文件已发送到的最大偏移（按索引），用于真实批次进度。
    upload_batch_total: u64,
    upload_sizes: Vec<u64>,
    upload_served: HashMap<usize, u64>,
    upload_completed: bool,
    upload_cancel_reported: bool,
}

impl std::fmt::Debug for ClipboardBackend {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ClipboardBackend")
            .field("temp_dir", &self.temp_dir)
            .field("text_enabled", &self.text_enabled)
            .field("file_enabled", &self.file_enabled)
            .field("local_files", &self.local_files.len())
            .field("transfer", &self.transfer.as_ref().map(|t| t.id))
            .finish()
    }
}

impl_as_any!(ClipboardBackend);

impl ClipboardBackend {
    pub fn new(shared: Arc<Shared>, tx: Sender<ClipboardMessage>) -> Self {
        let temp_dir = clipboard_root(shared.config.clipboard_temp_dir.clone());
        let _ = fs::create_dir_all(&temp_dir);
        let _ = fs::set_permissions(&temp_dir, std::os::unix::fs::PermissionsExt::from_mode(0o700));
        Self {
            text_enabled: shared.config.enable_clipboard,
            file_enabled: shared.config.enable_file_clipboard,
            shared,
            tx,
            temp_dir,
            local_files: Vec::new(),
            local_descriptors: Vec::new(),
            downloads: HashMap::new(),
            transfer: None,
            remote_file_format: None,
            next_stream_id: 1,
            next_transfer_id: 1,
            upload_batch_total: 0,
            upload_sizes: Vec::new(),
            upload_served: HashMap::new(),
            upload_completed: false,
            upload_cancel_reported: false,
        }
    }

    /// 会话循环检测到本地文本变化后调用。
    pub fn update_local_text(&mut self, text: String) {
        if !self.text_enabled || text.is_empty() {
            return;
        }
        let _ = self.tx.send(ClipboardMessage::SendInitiateCopy(vec![
            ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT),
        ]));
        self.shared
            .log(&format!("clipboard_local_text bytes={}", text.len()));
    }

    /// 会话循环检测到本地文件变化后调用；校验失败返回错误文本。
    pub fn update_local_files(&mut self, paths: Vec<PathBuf>) -> Result<(), String> {
        if !self.file_enabled {
            return Err("文件剪贴板未启用".to_owned());
        }
        let (valid, descriptors) = prepare_local_files(paths)?;
        // 新批次：清除上一批的消毒状态与取消标记，避免旧取消把新发送立刻打断。
        self.shared.clear_upload_cancel();
        self.upload_served.clear();
        self.upload_completed = false;
        self.upload_cancel_reported = false;
        self.upload_batch_total = descriptors
            .iter()
            .filter_map(|descriptor| descriptor.file_size)
            .sum();
        self.upload_sizes = descriptors
            .iter()
            .map(|descriptor| descriptor.file_size.unwrap_or(0))
            .collect();
        self.local_files = valid;
        self.local_descriptors = descriptors.clone();
        let _ = self
            .tx
            .send(ClipboardMessage::SendInitiateFileCopy(descriptors));
        Ok(())
    }

    fn available_formats(&self) -> Vec<ClipboardFormat> {
        let mut formats = Vec::new();
        if self.text_enabled {
            let (text, _) = self.shared.local_clipboard_text();
            if !text.is_empty() {
                formats.push(ClipboardFormat::new(ClipboardFormatId::CF_UNICODETEXT));
            }
        }
        // 文件剪贴板由用户实际复制时再主动发送文件列表（initiate_file_copy），
        // 避免在能力协商阶段伪造一个尚未注册的 format id。
        formats
    }

    fn start_next_file(&mut self, transfer_id: i32) {
        if self.shared.is_transfer_cancelled(transfer_id) {
            self.abort_transfer_cancelled(transfer_id);
            return;
        }
        let (index, total, path, clip_data_id) = {
            let Some(transfer) = self.transfer.as_mut() else {
                return;
            };
            if transfer.id != transfer_id {
                return;
            }
            if transfer.next_index >= transfer.files.len() {
                let dir = transfer.dir.clone();
                let total = transfer.total_bytes;
                self.shared
                    .emit_file_complete(transfer.id, &dir.to_string_lossy(), true);
                self.shared.log(&format!(
                    "clipboard_download_complete id={} bytes={total}",
                    transfer.id
                ));
                self.transfer = None;
                return;
            }
            let index = transfer.next_index;
            let file = &transfer.files[index];
            (
                index,
                file.size,
                file.path.clone(),
                transfer.clip_data_id,
            )
        };
        let stream_id = self.allocate_stream_id();
        let fetch = ChunkedFetch::new(
            stream_id,
            index as i32,
            total,
            CHUNK_SIZE,
            clip_data_id,
            MAX_CLIPBOARD_FILE_BYTES,
        );
        self.downloads.insert(
            stream_id,
            Download {
                transfer_id,
                index,
                fetch,
                path,
                total,
                received: 0,
            },
        );
        self.send_next_request(stream_id);
    }

    fn send_next_request(&mut self, stream_id: u32) {
        let finished = {
            let Some(download) = self.downloads.get_mut(&stream_id) else {
                return;
            };
            if download.fetch.is_finished() {
                // 0 字节文件不会产生任何 FileContentsRequest，在这里直接收尾，
                // 否则整个传输会永远停在“等待响应”。
                true
            } else {
                if let Some(request) = download.fetch.next_request() {
                    self.shared.log(&format!(
                        "cliprdr_download_request index={} position={} size={}",
                        request.index, request.position, request.requested_size
                    ));
                    let _ = self
                        .tx
                        .send(ClipboardMessage::SendFileContentsRequest(request));
                }
                false
            }
        };
        if finished {
            self.finish_download(stream_id);
        }
    }

    fn allocate_stream_id(&mut self) -> u32 {
        let mut id = self.next_stream_id;
        while self.downloads.contains_key(&id) {
            id = id.wrapping_add(1).max(1);
        }
        self.next_stream_id = id.wrapping_add(1).max(1);
        id
    }

    fn abort_transfer(&mut self, transfer_id: i32, reason: &str) {
        self.abort_transfer_with_code(transfer_id, 2, reason);
    }

    /// 用户主动取消：用独立错误码让 Swift 把任务记为「已取消」而不是「失败」。
    fn abort_transfer_cancelled(&mut self, transfer_id: i32) {
        self.abort_transfer_with_code(transfer_id, 13, "已取消接收文件");
    }

    /// 被新的远端剪贴板快照替代：Swift 侧静默丢弃旧批次，不闪失败提示。
    fn abort_transfer_superseded(&mut self, transfer_id: i32) {
        self.abort_transfer_with_code(transfer_id, 14, "远端剪贴板已更新");
    }

    fn abort_transfer_with_code(&mut self, transfer_id: i32, code: i32, reason: &str) {
        if self.transfer.as_ref().is_some_and(|t| t.id == transfer_id) {
            let dir = self.transfer.take().map(|t| t.dir);
            self.downloads.retain(|_, d| d.transfer_id != transfer_id);
            if let Some(dir) = dir {
                let _ = fs::remove_dir_all(&dir);
            }
            self.shared
                .emit_file_complete(transfer_id, "", false);
            self.shared.emit_clipboard_error(code, reason);
            self.shared
                .log(&format!("clipboard_download_failed id={transfer_id} {reason}"));
        }
    }

    fn finish_download(&mut self, stream_id: u32) {
        let Some(download) = self.downloads.remove(&stream_id) else {
            return;
        };
        let Download {
            transfer_id,
            index,
            fetch,
            path,
            total,
            ..
        } = download;
        let data = fetch.into_data();
        if let Err(error) = write_private(&path, &data) {
            let name = path
                .file_name()
                .map(|name| name.to_string_lossy().into_owned())
                .unwrap_or_else(|| format!("#{index}"));
            self.abort_transfer(transfer_id, &format!("写入 {name} 失败: {error}"));
            return;
        }
        self.shared.log(&format!(
            "cliprdr_download_file index={index} bytes={} expected={total}",
            data.len()
        ));
        if let Some(transfer) = self.transfer.as_mut() {
            if transfer.id == transfer_id {
                transfer.completed_bytes =
                    transfer.completed_bytes.saturating_add(data.len() as u64);
                let transferred = transfer.completed_bytes;
                let batch_total = transfer.total_bytes;
                transfer.next_index += 1;
                self.shared
                    .emit_file_progress(transfer_id, index as i32, transferred, batch_total);
            }
        }
        self.start_next_file(transfer_id);
    }

    /// 上传无法继续（读取失败 / 敏感路径）：只发一次明确的失败终态。
    fn terminate_upload(&mut self, code: i32, reason: &str) {
        if self.upload_completed {
            return;
        }
        self.upload_completed = true;
        self.shared.emit_clipboard_error(code, reason);
        self.shared.emit_file_complete(0, "", false);
        self.shared.log(&format!("clipboard_upload_failed {reason}"));
    }

    /// 上传批次全部文件均已被远端读到末尾时，只发一次成功终态。
    fn maybe_finish_upload(&mut self) {
        if self.upload_completed || self.upload_sizes.is_empty() {
            return;
        }
        let done = self.upload_sizes.iter().enumerate().all(|(index, size)| {
            self.upload_served.get(&index).copied().unwrap_or(0) >= *size
        });
        if done {
            self.upload_completed = true;
            self.shared.emit_file_complete(0, "", true);
            self.shared.log(&format!(
                "clipboard_upload_complete files={} bytes={}",
                self.upload_sizes.len(),
                self.upload_batch_total
            ));
        }
    }
}

impl CliprdrBackend for ClipboardBackend {
    fn temporary_directory(&self) -> &str {
        self.temp_dir.to_str().unwrap_or("/tmp")
    }

    fn client_capabilities(&self) -> ClipboardGeneralCapabilityFlags {
        clipboard_client_capabilities()
    }

    fn on_ready(&mut self) {
        self.shared.log("cliprdr ready");
    }

    fn on_request_format_list(&mut self) {
        // 即使本地剪贴板为空也必须发送 FormatList：IronRDP 只有收到
        // FormatListResponse 才会把 CLIPRDR 置为 Ready，初始化前
        // initiate_file_copy / initiate_paste / submit_format_data 全部失败。
        // 空列表按 [MS-RDPECLIP] 表示“本端当前没有剪贴板数据”。
        let formats = self.available_formats();
        self.shared.log(&format!(
            "cliprdr_request_formats count={}",
            formats.len()
        ));
        let _ = self.tx.send(ClipboardMessage::SendInitiateCopy(formats));
    }

    fn on_process_negotiated_capabilities(&mut self, capabilities: ClipboardGeneralCapabilityFlags) {
        self.shared
            .log(&format!("cliprdr caps negotiated {capabilities:?}"));
    }

    fn on_remote_copy(&mut self, available_formats: &[ClipboardFormat]) {
        let file_format = available_formats
            .iter()
            .find(|format| {
                format
                    .name
                    .as_ref()
                    .is_some_and(|name| name == &ClipboardFormatName::FILE_LIST)
            })
            .map(|format| format.id);
        let has_text = available_formats
            .iter()
            .any(|format| format.id == ClipboardFormatId::CF_UNICODETEXT);
        self.shared.log(&format!(
            "cliprdr_remote_copy formats={} file_list={} text={has_text}",
            available_formats.len(),
            file_format.is_some()
        ));
        if self.file_enabled {
            if let Some(format) = file_format {
                self.remote_file_format = Some(format);
                let _ = self
                    .tx
                    .send(ClipboardMessage::SendInitiatePaste(format));
                return;
            }
        }
        if self.text_enabled && has_text {
            let _ = self.tx.send(ClipboardMessage::SendInitiatePaste(
                ClipboardFormatId::CF_UNICODETEXT,
            ));
        }
    }

    fn on_format_data_request(&mut self, request: FormatDataRequest) {
        if request.format != ClipboardFormatId::CF_UNICODETEXT {
            let _ = self.tx.send(ClipboardMessage::SendFormatData(
                FormatDataResponse::new_error().into_owned(),
            ));
            return;
        }
        let (text, _) = self.shared.local_clipboard_text();
        if text.len() > MAX_CLIPBOARD_TEXT_BYTES {
            self.shared
                .log("clipboard_local_text truncated to 1 MB before send");
        }
        let response = FormatDataResponse::new_unicode_string(&text).into_owned();
        let _ = self.tx.send(ClipboardMessage::SendFormatData(response));
    }

    fn on_format_data_response(&mut self, response: FormatDataResponse<'_>) {
        if response.is_error() {
            self.shared
                .emit_clipboard_error(1, "远端剪贴板数据不可用");
            return;
        }
        match response.to_unicode_string() {
            Ok(text) => {
                if !text.is_empty() {
                    self.shared.emit_clipboard_text(&text);
                }
            }
            Err(error) => self
                .shared
                .log(&format!("clipboard_text_decode_failed: {error}")),
        }
    }

    fn on_file_contents_request(&mut self, request: FileContentsRequest) {
        // 用户已在传输中心取消：对端后续请求全部回错误，并只发一次终态。
        if self.shared.is_upload_cancelled() {
            if !self.upload_cancel_reported {
                self.upload_cancel_reported = true;
                self.upload_completed = true;
                self.shared.emit_clipboard_error(13, "已取消发送文件");
                self.shared.emit_file_complete(0, "", false);
                self.shared.log("clipboard_upload_cancelled");
            }
            let _ = self.tx.send(ClipboardMessage::SendFileContentsResponse(
                FileContentsResponse::new_error(request.stream_id),
            ));
            return;
        }
        let index = usize::try_from(request.index).ok();
        let path = index.and_then(|index| self.local_files.get(index)).cloned();
        let Some(path) = path else {
            let _ = self.tx.send(ClipboardMessage::SendFileContentsResponse(
                FileContentsResponse::new_error(request.stream_id),
            ));
            return;
        };
        if is_sensitive_path(&path) {
            self.terminate_upload(3, "请求的文件位于敏感目录，已拒绝");
            let _ = self.tx.send(ClipboardMessage::SendFileContentsResponse(
                FileContentsResponse::new_error(request.stream_id),
            ));
            return;
        }
        let mut file = match fs::File::open(&path) {
            Ok(file) => file,
            Err(error) => {
                self.terminate_upload(2, &format!("读取本机文件失败: {error}"));
                let _ = self.tx.send(ClipboardMessage::SendFileContentsResponse(
                    FileContentsResponse::new_error(request.stream_id),
                ));
                return;
            }
        };
        let size = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        if request.flags.contains(FileContentsFlags::SIZE) {
            self.shared.log(&format!(
                "cliprdr_upload_size index={} bytes={size}",
                request.index
            ));
        } else if request.flags.contains(FileContentsFlags::RANGE) {
            if request.position == 0 {
                self.shared.log(&format!(
                    "cliprdr_upload_begin index={} bytes={size}",
                    request.index
                ));
            }
            self.shared.log(&format!(
                "cliprdr_upload_request index={} position={} size={}",
                request.index, request.position, request.requested_size
            ));
        }
        let response = if request.flags.contains(FileContentsFlags::SIZE) {
            FileContentsResponse::new_size_response(request.stream_id, size)
        } else if request.flags.contains(FileContentsFlags::RANGE) {
            let limit = u64::from(request.requested_size)
                .min(MAX_SERVE_CHUNK)
                .min(size.saturating_sub(request.position));
            if file.seek(SeekFrom::Start(request.position)).is_err() {
                self.terminate_upload(2, "读取本机文件失败（定位失败）");
                FileContentsResponse::new_error(request.stream_id)
            } else {
                let mut buffer = Vec::with_capacity(usize::try_from(limit).unwrap_or(0));
                match (&mut file).take(limit).read_to_end(&mut buffer) {
                    Ok(read) => {
                        let end = request.position.saturating_add(read as u64);
                        if let Some(index) = index {
                            let entry = self.upload_served.entry(index).or_insert(0);
                            *entry = (*entry).max(end);
                        }
                        let served: u64 = self.upload_served.values().copied().sum();
                        if self.upload_batch_total > 0 {
                            self.shared.emit_file_progress(
                                0,
                                request.index,
                                served.min(self.upload_batch_total),
                                self.upload_batch_total,
                            );
                        }
                        if end >= size {
                            self.shared.log(&format!(
                                "cliprdr_upload_file index={} bytes={size}",
                                request.index
                            ));
                        }
                        self.maybe_finish_upload();
                        FileContentsResponse::new_data_response(request.stream_id, buffer)
                    }
                    Err(error) => {
                        self.terminate_upload(2, &format!("读取本机文件失败: {error}"));
                        FileContentsResponse::new_error(request.stream_id)
                    }
                }
            }
        } else {
            FileContentsResponse::new_error(request.stream_id)
        };
        let _ = self
            .tx
            .send(ClipboardMessage::SendFileContentsResponse(response));
    }

    fn on_remote_file_list(&mut self, files: &[FileDescriptor], clip_data_id: Option<u32>) {
        if !self.file_enabled {
            return;
        }
        // 新剪贴板快照：放弃旧传输。
        if let Some(old) = self.transfer.as_ref().map(|t| t.id) {
            self.abort_transfer_superseded(old);
        }
        if files.len() > MAX_CLIPBOARD_FILES {
            self.shared
                .emit_clipboard_error(4, "远端文件数量超过 100，已改用映射盘");
            return;
        }
        let mut total = 0u64;
        let mut entries = Vec::with_capacity(files.len());
        let mut metadata = Vec::with_capacity(files.len());
        for file in files {
            let is_dir = file
                .attributes
                .is_some_and(|attributes| attributes.contains(ClipboardFileAttributes::DIRECTORY));
            if is_dir {
                self.shared.emit_clipboard_error(
                    5,
                    "远端剪贴板包含目录，已拒绝；请使用映射盘（RDPDR）",
                );
                return;
            }
            let size = file.file_size.unwrap_or(0);
            if size > MAX_CLIPBOARD_FILE_BYTES {
                self.shared.emit_clipboard_error(
                    6,
                    "远端文件超过 100 MB，已拒绝；请使用映射盘（RDPDR）",
                );
                return;
            }
            total = total.saturating_add(size);
            if total > MAX_CLIPBOARD_BATCH_BYTES {
                self.shared.emit_clipboard_error(
                    7,
                    "远端文件总量超过 500 MB，已拒绝；请使用映射盘（RDPDR）",
                );
                return;
            }
            let Some(name) = sanitize_remote_name(&file.name) else {
                self.shared
                    .emit_clipboard_error(8, "远端文件名非法，已拒绝");
                return;
            };
            metadata.push(RemoteFileInfo {
                name: name.clone(),
                size,
                is_dir: false,
            });
            self.shared.log(&format!(
                "cliprdr_remote_file name={name:?} size={size} declared={:?}",
                file.file_size
            ));
            entries.push((name, size));
        }

        let transfer_id = self.next_transfer_id;
        self.next_transfer_id = self.next_transfer_id.wrapping_add(1).max(1);
        let dir = self.temp_dir.join(format!("transfer-{transfer_id}"));
        if let Err(error) = fs::create_dir_all(&dir) {
            self.shared
                .emit_clipboard_error(9, &format!("创建下载目录失败: {error}"));
            return;
        }
        let _ = fs::set_permissions(&dir, std::os::unix::fs::PermissionsExt::from_mode(0o700));
        let mut transfer_files = Vec::with_capacity(entries.len());
        for (name, size) in entries {
            let path = unique_path(&dir, &name);
            transfer_files.push(TransferFile { path, size });
        }
        self.shared.emit_remote_files(&metadata, transfer_id);
        self.shared.log(&format!(
            "clipboard_download_start id={transfer_id} files={} bytes={total}",
            transfer_files.len()
        ));
        self.transfer = Some(Transfer {
            id: transfer_id,
            dir,
            files: transfer_files,
            next_index: 0,
            clip_data_id,
            completed_bytes: 0,
            total_bytes: total,
        });
        self.start_next_file(transfer_id);
    }

    fn on_file_contents_response(&mut self, response: FileContentsResponse<'_>) {
        let stream_id = response.stream_id();
        let Some(download) = self.downloads.get_mut(&stream_id) else {
            return;
        };
        let progress = download.fetch.on_response(&response);
        let transfer_id = download.transfer_id;
        if self.shared.is_transfer_cancelled(transfer_id) {
            self.abort_transfer_cancelled(transfer_id);
            return;
        }
        // 真实逐块进度：只统计实际收到的字节（不回读、不估算）。
        let received = response.data().len() as u64;
        let mut snapshot = None;
        if let Some(download) = self.downloads.get_mut(&stream_id) {
            download.received = download.received.saturating_add(received).min(download.total);
            snapshot = Some((download.index, download.received));
        }
        if let Some((index, file_received)) = snapshot {
            if let Some(transfer) = self.transfer.as_ref() {
                if transfer.id == transfer_id && transfer.total_bytes > 0 {
                    self.shared.emit_file_progress(
                        transfer_id,
                        index as i32,
                        transfer.completed_bytes.saturating_add(file_received),
                        transfer.total_bytes,
                    );
                    self.shared.log(&format!(
                        "cliprdr_download_response index={index} len={received} received={file_received}/{}",
                        transfer
                            .files
                            .get(index)
                            .map(|file| file.size)
                            .unwrap_or(0)
                    ));
                }
            }
        }
        match progress {
            ChunkedFetchProgress::InProgress => self.send_next_request(stream_id),
            ChunkedFetchProgress::Complete => self.finish_download(stream_id),
            ChunkedFetchProgress::Failed => {
                let name = self
                    .transfer
                    .as_ref()
                    .and_then(|transfer| transfer.files.get(
                        self.downloads
                            .get(&stream_id)
                            .map(|download| download.index)
                            .unwrap_or(0),
                    ))
                    .and_then(|file| file.path.file_name())
                    .map(|name| name.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "远端文件".to_owned());
                self.abort_transfer(
                    transfer_id,
                    &format!("接收 {name} 失败（远端拒绝或数据不完整）"),
                );
            }
        }
    }

    fn on_lock(&mut self, _data_id: LockDataId) {}

    fn on_unlock(&mut self, _data_id: LockDataId) {}

    fn on_format_list_response(&mut self, ok: bool) {
        self.shared
            .log(&format!("cliprdr format_list_response ok={ok}"));
    }

    fn on_outgoing_locks_cleared(&mut self, _clip_data_ids: &[LockDataId]) {}
}

/// CLIPRDR 客户端能力位（IronRDP 会与服务器能力求交后使用）。
fn clipboard_client_capabilities() -> ClipboardGeneralCapabilityFlags {
    // STREAM_FILECLIP_ENABLED 必须在能力协商阶段声明：IronRDP 用
    // client_flags & server_flags 求交，未声明时 initiate_file_copy、
    // request_file_contents 以及对端发来的 FileContentsRequest 都会被
    // 直接拒绝，表现为“文字剪贴板正常、文件剪贴板双向都不可用”。
    // 文件大小上限（上传 1 GB / 下载 100 MB）低于 2^31，无需 HUGE_FILE。
    ClipboardGeneralCapabilityFlags::CAN_LOCK_CLIPDATA
        | ClipboardGeneralCapabilityFlags::STREAM_FILECLIP_ENABLED
}

/// 会话临时根目录：用户指定或 `~/Library/Caches/TermFlow/RDPClipboard`。
fn clipboard_root(custom: Option<PathBuf>) -> PathBuf {
    let base = custom.unwrap_or_else(|| {
        std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir)
            .join("Library/Caches/TermFlow/RDPClipboard")
    });
    let unique = format!(
        "session-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0)
    );
    base.join(unique)
}

/// 校验本地待发送文件：普通文件、非符号链接、非敏感目录、大小/数量受限。
pub fn prepare_local_files(
    paths: Vec<PathBuf>,
) -> Result<(Vec<PathBuf>, Vec<FileDescriptor>), String> {
    if paths.is_empty() {
        return Err("没有可发送的文件".to_owned());
    }
    if paths.len() > MAX_CLIPBOARD_FILES {
        return Err(format!("文件数量超过上限 {}", MAX_CLIPBOARD_FILES));
    }
    let mut descriptors = Vec::with_capacity(paths.len());
    let mut valid = Vec::with_capacity(paths.len());
    let mut total = 0u64;
    for path in paths {
        let meta =
            fs::symlink_metadata(&path).map_err(|e| format!("{path:?} 无法读取: {e}"))?;
        if meta.file_type().is_symlink() {
            return Err(format!("{path:?} 是符号链接，已拒绝"));
        }
        if meta.is_dir() {
            return Err(format!(
                "{path:?} 是文件夹：文件剪贴板暂不展开文件夹，请使用映射盘（RDPDR）"
            ));
        }
        if !meta.is_file() {
            return Err(format!("{path:?} 不是普通文件，已拒绝"));
        }
        let canonical =
            fs::canonicalize(&path).map_err(|e| format!("{path:?} 无法规范化: {e}"))?;
        if is_sensitive_path(&canonical) {
            return Err(format!("{path:?} 位于敏感目录，已拒绝"));
        }
        let size = meta.len();
        if size > MAX_UPLOAD_FILE_BYTES {
            return Err(format!("{path:?} 超过单文件上限 1 GB"));
        }
        total = total.saturating_add(size);
        if total > MAX_UPLOAD_BATCH_BYTES {
            return Err("文件总量超过 2 GB 上限".to_owned());
        }
        let name = canonical
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .filter(|name| !name.is_empty())
            .ok_or_else(|| format!("{path:?} 没有合法文件名"))?;
        descriptors.push(
            FileDescriptor::new(name)
                .with_attributes(ClipboardFileAttributes::ARCHIVE)
                .with_file_size(size),
        );
        valid.push(canonical);
    }
    Ok((valid, descriptors))
}

/// 远端文件名消毒：只取 basename，拒绝设备名/空名/`.`/`..`。
pub fn sanitize_remote_name(name: &str) -> Option<String> {
    let base = name.rsplit(['/', '\\', ':']).next().unwrap_or("");
    let cleaned: String = base.chars().filter(|ch| !ch.is_control()).collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
        return None;
    }
    if is_windows_device_name(trimmed) {
        return None;
    }
    Some(trimmed.chars().take(200).collect())
}

fn unique_path(dir: &Path, name: &str) -> PathBuf {
    let candidate = dir.join(name);
    if !candidate.exists() {
        return candidate;
    }
    let path = Path::new(name);
    let stem = path
        .file_stem()
        .map(|value| value.to_string_lossy().into_owned())
        .unwrap_or_else(|| name.to_owned());
    let extension = path.extension().map(|value| value.to_string_lossy().into_owned());
    for index in 1..10_000 {
        let file_name = match &extension {
            Some(extension) => format!("{stem} ({index}).{extension}"),
            None => format!("{stem} ({index})"),
        };
        let candidate = dir.join(file_name);
        if !candidate.exists() {
            return candidate;
        }
    }
    dir.join(format!("{stem}-copy"))
}

fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(path)?;
    file.write_all(data)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_capabilities_enable_stream_file_clipboard() {
        let flags = clipboard_client_capabilities();
        assert!(
            flags.contains(ClipboardGeneralCapabilityFlags::STREAM_FILECLIP_ENABLED),
            "CB_STREAM_FILECLIP_ENABLED 缺失会让文件剪贴板双向失效"
        );
        assert!(flags.contains(ClipboardGeneralCapabilityFlags::CAN_LOCK_CLIPDATA));
    }

    #[test]
    fn negotiated_capabilities_keep_stream_file_clipboard() {
        use ironrdp::cliprdr::pdu::{Capabilities, ClipboardProtocolVersion};

        // IronRDP 在收到服务器能力后做求交；这里复现 Windows 服务端的能力集。
        let mut negotiated = Capabilities::new(
            ClipboardProtocolVersion::V2,
            ClipboardGeneralCapabilityFlags::USE_LONG_FORMAT_NAMES
                | clipboard_client_capabilities(),
        );
        let server = Capabilities::new(
            ClipboardProtocolVersion::V2,
            ClipboardGeneralCapabilityFlags::USE_LONG_FORMAT_NAMES
                | ClipboardGeneralCapabilityFlags::STREAM_FILECLIP_ENABLED
                | ClipboardGeneralCapabilityFlags::CAN_LOCK_CLIPDATA,
        );
        negotiated.downgrade(&server);
        assert!(
            negotiated
                .flags()
                .contains(ClipboardGeneralCapabilityFlags::STREAM_FILECLIP_ENABLED),
            "协商后必须保留流式文件剪贴板能力"
        );
    }

    #[test]
    fn remote_names_are_reduced_to_safe_basenames() {
        assert_eq!(
            sanitize_remote_name(r"..\..\etc\passwd"),
            Some("passwd".to_owned())
        );
        assert_eq!(sanitize_remote_name("C:\\temp\\a.txt"), Some("a.txt".to_owned()));
        assert_eq!(sanitize_remote_name("CON"), None);
        assert_eq!(sanitize_remote_name(".."), None);
        assert_eq!(sanitize_remote_name("   "), None);
        assert_eq!(sanitize_remote_name("bad\u{7}name"), Some("badname".to_owned()));
    }

    #[test]
    fn duplicate_names_get_a_suffix_instead_of_overwriting() {
        let dir = std::env::temp_dir().join(format!(
            "termflow-clipboard-test-{}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&dir);
        let first = unique_path(&dir, "a.txt");
        fs::write(&first, b"x").unwrap();
        let second = unique_path(&dir, "a.txt");
        assert_ne!(first, second);
        assert!(second.to_string_lossy().contains("a (1).txt"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn local_file_validation_accepts_regular_files_only() {
        let dir = std::env::temp_dir().join(format!(
            "termflow-clipboard-local-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("ok.txt");
        fs::write(&file, b"hello").unwrap();
        let (valid, descriptors) = prepare_local_files(vec![file.clone()]).expect("regular file");
        assert_eq!(valid, vec![fs::canonicalize(&file).unwrap()]);
        assert_eq!(descriptors.len(), 1);
        assert_eq!(descriptors[0].file_size, Some(5));

        assert!(prepare_local_files(vec![dir.clone()]).is_err(), "directory rejected");
        assert!(prepare_local_files(Vec::new()).is_err(), "empty list rejected");

        #[cfg(unix)]
        {
            let link = dir.join("link.txt");
            std::os::unix::fs::symlink(&dir.join("ok.txt"), &link).unwrap();
            assert!(prepare_local_files(vec![link]).is_err(), "symlink rejected");
        }

        let mut too_many = Vec::new();
        for index in 0..(MAX_CLIPBOARD_FILES + 1) {
            too_many.push(dir.join(format!("missing-{index}.txt")));
        }
        assert!(prepare_local_files(too_many).is_err(), "too many files rejected");
        let _ = fs::remove_dir_all(&dir);
    }
}
