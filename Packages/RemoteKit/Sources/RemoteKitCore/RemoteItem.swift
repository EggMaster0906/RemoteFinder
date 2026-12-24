import Foundation

/// 遠端檔案或資料夾
public struct RemoteItem: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable, Hashable { case file, directory, symlink, other }

    public let path: RemotePath
    public let kind: Kind
    public let size: UInt64?
    public let modified: Date?
    /// POSIX 權限（含檔案類型位元）。Windows 主機的值為合成值，UI 不顯示
    public let permissions: UInt32?

    public var id: RemotePath { path }
    /// 檔名（即路徑的最後一個成分；根目錄沒有名稱）
    public var name: RemoteName? { path.lastComponent }

    public init(path: RemotePath, kind: Kind, size: UInt64?, modified: Date?, permissions: UInt32?) {
        self.path = path
        self.kind = kind
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }
}

extension RemoteItem.Kind {
    /// 由 st_mode 的檔案類型位元判斷
    public init(mode: UInt32) {
        switch mode & 0o170000 {
        case 0o040000: self = .directory
        case 0o100000: self = .file
        case 0o120000: self = .symlink
        default: self = .other
        }
    }
}

/// 目錄列表的一筆結果。名稱無法無損取得原始 bytes 時（Citadel 以 U+FFFD 替換非 UTF-8 bytes），
/// 只保留顯示名稱，UI 顯示但停用所有操作（ADR-14）。
public enum RemoteDirectoryEntry: Sendable, Hashable {
    case item(RemoteItem)
    case nameUnavailable(displayName: String)
}
