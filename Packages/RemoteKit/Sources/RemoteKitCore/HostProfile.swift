import Foundation

/// 一台主機解析後的連線設定（來自 `ssh -G`，ADR-4）
public struct HostProfile: Identifiable, Sendable, Hashable {
    /// `~/.ssh/config` 中的 alias，作為 id
    public let alias: String
    public var hostname: String
    public var user: String
    public var port: Int
    /// 已展開 `~` 並過濾為實際存在的檔案，依序嘗試
    public var identityFiles: [URL]
    /// `ssh -G` 的 `userknownhostsfile`，已過濾為實際存在的檔案（唯讀）
    public var knownHostsFiles: [URL]
    /// 首次連線後偵測
    public var platform: HostPlatform

    public var id: String { alias }

    public init(alias: String, hostname: String, user: String, port: Int,
                identityFiles: [URL], knownHostsFiles: [URL], platform: HostPlatform = .unknown) {
        self.alias = alias
        self.hostname = hostname
        self.user = user
        self.port = port
        self.identityFiles = identityFiles
        self.knownHostsFiles = knownHostsFiles
        self.platform = platform
    }
}
