import Foundation

/// 遠端路徑。**禁止**在任何地方以 String 拼接遠端路徑。
///
/// - POSIX：`/home/user` → components `["home", "user"]`
/// - Windows（Win32-OpenSSH）：`/C:/Users/admin` → components `["C:", "Users", "admin"]`；
///   根目錄 `/` 會列出所有磁碟
/// - `currentDirectory` 代表 SFTP 的 `"."`，只用於首次 realpath 偵測平台
public struct RemotePath: Hashable, Sendable {
    enum Anchor: Hashable, Sendable { case root, current }

    public let platform: HostPlatform
    public let components: [RemoteName]
    let anchor: Anchor

    /// 絕對路徑
    public init(platform: HostPlatform, components: [RemoteName]) {
        self.platform = platform
        self.components = components
        self.anchor = .root
    }

    private init(current: Void) {
        platform = .unknown
        components = []
        anchor = .current
    }

    public static func root(_ platform: HostPlatform) -> RemotePath {
        RemotePath(platform: platform, components: [])
    }

    /// 代表 `"."`（platform 為 `.unknown`）
    public static let currentDirectory = RemotePath(current: ())

    public var isRoot: Bool { anchor == .root && components.isEmpty }
    public var isCurrentDirectory: Bool { anchor == .current }

    public var lastComponent: RemoteName? { components.last }

    public func appending(_ name: RemoteName) -> RemotePath {
        precondition(anchor == .root, "currentDirectory 不能附加路徑成分")
        return RemotePath(platform: platform, components: components + [name])
    }

    public func appending(_ names: [RemoteName]) -> RemotePath {
        names.reduce(self) { $0.appending($1) }
    }

    /// 上一層；根目錄與 currentDirectory 為 nil
    public var parent: RemotePath? {
        guard anchor == .root, !components.isEmpty else { return nil }
        return RemotePath(platform: platform, components: Array(components.dropLast()))
    }

    /// Windows 路徑的磁碟（例如 `C:`）
    public var windowsDrive: RemoteName? {
        platform == .windows ? components.first : nil
    }

    /// 送給 SFTP 伺服器的原始 bytes
    public var sftpBytes: Data {
        if anchor == .current { return Data(".".utf8) }
        var data = Data("/".utf8)
        for (index, name) in components.enumerated() {
            if index > 0 { data.append(UInt8(ascii: "/")) }
            data.append(name.raw)
        }
        // Windows 只有磁碟時為 "/C:/"（Win32-OpenSSH 的 realpath 也回傳這個形式）
        if platform == .windows, components.count == 1 { data.append(UInt8(ascii: "/")) }
        return data
    }

    /// 送給 SFTP 伺服器的字串；含非 UTF-8 的成分時為 nil（呼叫端必須拒絕送出，見 ADR-14）
    public var sftpString: String? {
        String(validating: sftpBytes, as: UTF8.self)
    }

    /// 顯示用字串：POSIX 為 `/home/user`；Windows 為 `C:\Users\admin`（根目錄為 `/`）
    public var displayString: String {
        if anchor == .current { return "." }
        if platform == .windows, let drive = components.first {
            let rest = components.dropFirst().map(\.display)
            return ([drive.display] + rest).joined(separator: "\\") + (rest.isEmpty ? "\\" : "")
        }
        return "/" + components.map(\.display).joined(separator: "/")
    }

    /// 帶主機名稱時使用 SFTP 格式；單獨複製採用主機原生的路徑格式。
    public func clipboardString(hostAlias: String? = nil) -> String? {
        guard !isCurrentDirectory, let path = sftpString, !path.unicodeScalars.contains("\u{FFFD}") else { return nil }
        if let hostAlias { return "\(hostAlias):\(path)" }
        return displayString
    }

    // MARK: 解析

    /// 解析伺服器回傳的絕對路徑（例如 realpath 結果）。會處理 `.`、`..` 與重複的 `/`。
    public init(sftpBytes bytes: Data, platform: HostPlatform) throws {
        guard let first = bytes.first else { throw RemotePathError.empty }
        guard first == UInt8(ascii: "/") else {
            throw RemotePathError.notAbsolute(String(decoding: bytes, as: UTF8.self))
        }
        var result: [RemoteName] = []
        for segment in bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: true) {
            let raw = Data(segment)
            if raw == Data(".".utf8) { continue }
            if raw == Data("..".utf8) {
                if !result.isEmpty { result.removeLast() }
                continue
            }
            // split 已排除 "/"；NUL 屬於異常輸入
            guard let name = RemoteName(raw: raw) else {
                throw RemotePathError.notAbsolute(String(decoding: bytes, as: UTF8.self))
            }
            result.append(name)
        }
        if platform == .windows, let drive = result.first, !RemotePath.isDriveName(drive) {
            throw RemotePathError.invalidWindowsDrive(String(decoding: bytes, as: UTF8.self))
        }
        self.init(platform: platform, components: result)
    }

    public init(sftpString string: String, platform: HostPlatform) throws {
        try self.init(sftpBytes: Data(string.utf8), platform: platform)
    }

    /// 解析使用者輸入（F4「前往路徑」）。Windows 另外接受 `C:\Users`、`C:/Users`、`/C:/Users`。
    public init(userInput: String, platform: HostPlatform) throws {
        let trimmed = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RemotePathError.empty }
        if platform == .windows {
            var normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
            if !normalized.hasPrefix("/") { normalized = "/" + normalized }
            try self.init(sftpString: normalized, platform: .windows)
        } else {
            try self.init(sftpString: trimmed, platform: platform)
        }
    }

    /// `C:` 形式（單一 ASCII 字母加冒號）
    public static func isDriveName(_ name: RemoteName) -> Bool {
        let b = Array(name.raw)
        return b.count == 2 && HostPlatform.isASCIILetter(b[0]) && b[1] == UInt8(ascii: ":")
    }
}

extension RemotePath: CustomStringConvertible {
    public var description: String { displayString }
}
