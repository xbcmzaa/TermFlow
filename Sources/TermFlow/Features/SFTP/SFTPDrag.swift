import Foundation
import UniformTypeIdentifiers

// MARK: - SFTP 双栏拖拽载荷（v0.13.0）
// 方向一：远程条目 → 本地面板（同窗口内拖动）→ 自定义 UTType + JSON 载荷；
// 方向二：本地文件/Finder 原生文件 → 远程面板 → public.file-url（NSItemProvider(contentsOf:)）。
// UTType 标识符 com.termflow.remote-entry 已在应用 Info.plist 的 UTExportedTypeDeclarations 声明。

extension UTType {
    /// 远程条目拖拽类型（应用内）
    static let termFlowRemoteEntry = UTType(exportedAs: "com.termflow.remote-entry")
}

struct RemoteDragPayload: Codable, Equatable, Sendable {
    let name: String
    let absolutePath: String
    let isDirectory: Bool

    var jsonString: String {
        (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func decode(_ json: String) -> RemoteDragPayload? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RemoteDragPayload.self, from: data)
    }
}