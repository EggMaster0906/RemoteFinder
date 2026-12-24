import Foundation
import RemoteKitCore

/// SFTP 傳輸層抽象（ADR-2、ADR-14）。公開介面只使用專案型別，日後可替換實作而不改介面。
public protocol SFTPTransport: Sendable {
    /// 連線並驗證 host key。未知或不符時丟出 `HostKeyError`。
    func connect(_ profile: HostProfile, verifier: HostKeyVerifier) async throws
    func disconnect() async
    /// 解析路徑；`RemotePath.currentDirectory` 會回傳家目錄並偵測平台
    func realpath(_ path: RemotePath) async throws -> RemotePath
    /// 不含 `.`、`..`
    func listDirectory(_ path: RemotePath) async throws -> [RemoteDirectoryEntry]
    /// 跟隨 symlink
    func stat(_ path: RemotePath) async throws -> RemoteItem
    func read(_ path: RemotePath, offset: UInt64, length: UInt32) async throws -> Data
    /// 下載到 `local`（覆寫）。失敗或取消時刪除不完整的本機檔案。`progress` 回報累計 bytes。
    func download(_ path: RemotePath, to local: URL, progress: @Sendable (UInt64) -> Void) async throws
    /// 上傳並覆寫遠端檔案。`progress` 回報累計 bytes。
    func upload(_ local: URL, to path: RemotePath, progress: @Sendable (UInt64) -> Void) async throws
    func makeDirectory(_ path: RemotePath) async throws
    func rename(_ from: RemotePath, to: RemotePath) async throws
    func removeFile(_ path: RemotePath) async throws
    func removeDirectory(_ path: RemotePath) async throws
}

public enum TransportError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case connectionFailed(host: String, message: String)
    case noUsablePrivateKey(alias: String, triedPaths: [String])
    case authenticationFailed(alias: String)
    case connectionLost
    case timedOut(operation: String)
    /// 路徑含非 UTF-8 成分，Citadel 無法無損送出（ADR-14）
    case pathNotEncodable(String)
    case noSuchFile(String)
    case permissionDenied(String)
    case operationFailed(path: String, message: String)
    case unsupported(String)
    case invalidResponse(String)
    case localFile(path: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: "尚未連線"
        case let .connectionFailed(host, message): "無法連線到 \(host)：\(message)"
        case let .noUsablePrivateKey(alias, paths):
            paths.isEmpty
                ? "主機「\(alias)」沒有可用的私鑰檔（請在 ~/.ssh/config 設定 IdentityFile）"
                : "主機「\(alias)」沒有可用的 ed25519 私鑰（已嘗試：\(paths.joined(separator: "、"))；不支援有 passphrase 的私鑰）"
        case let .authenticationFailed(alias): "主機「\(alias)」拒絕了所有私鑰"
        case .connectionLost: "連線中斷"
        case let .timedOut(operation): "\(operation)逾時"
        case let .pathNotEncodable(p): "路徑含有無法正確編碼的檔名，無法操作：\(p)"
        case let .noSuchFile(p): "找不到檔案或資料夾：\(p)"
        case let .permissionDenied(p): "沒有權限：\(p)"
        case let .operationFailed(p, message): "操作失敗：\(p)（\(message)）"
        case let .unsupported(p): "伺服器不支援此操作：\(p)"
        case let .invalidResponse(message): "伺服器回應無法解析：\(message)"
        case let .localFile(p, message): "本機檔案錯誤：\(p)（\(message)）"
        }
    }
}

/// Unicode scalar 層級檢查 U+FFFD（Citadel 解碼非 UTF-8 bytes 時補入的替代字元）
func containsReplacementCharacter(_ s: String) -> Bool {
    s.unicodeScalars.contains("\u{FFFD}")
}
