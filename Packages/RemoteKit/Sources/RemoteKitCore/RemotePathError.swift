import Foundation

public enum RemotePathError: Error, Equatable, Sendable, LocalizedError {
    /// 不是以 `/` 開頭的絕對路徑
    case notAbsolute(String)
    /// Windows 路徑的第一層不是磁碟代號（例如 `C:`）
    case invalidWindowsDrive(String)
    /// 路徑為空或無法解析
    case empty

    public var errorDescription: String? {
        switch self {
        case let .notAbsolute(p): "路徑必須以「/」開頭：\(p)"
        case let .invalidWindowsDrive(p): "Windows 路徑必須以磁碟代號開頭（例如 C:）：\(p)"
        case .empty: "路徑是空的"
        }
    }
}
