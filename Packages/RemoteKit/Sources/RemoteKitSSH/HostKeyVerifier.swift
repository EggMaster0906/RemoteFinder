import Crypto
import Foundation
import RemoteKitCore

/// 伺服器的 host key（OpenSSH 格式的類型與 base64 公鑰）
public struct HostKey: Sendable, Hashable {
    public let keyType: String
    public let base64: String

    public init(keyType: String, base64: String) {
        self.keyType = keyType
        self.base64 = base64
    }

    /// 解析 `"ssh-ed25519 AAAA... [comment]"`
    public init?(openSSH: String) {
        let parts = openSSH.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, Data(base64Encoded: String(parts[1])) != nil else { return nil }
        self.init(keyType: String(parts[0]), base64: String(parts[1]))
    }

    public var openSSHString: String { "\(keyType) \(base64)" }

    /// 與 `ssh-keygen -l` 相同格式的 SHA256 指紋，例如 `SHA256:WMWtj4sx...`
    public var fingerprintSHA256: String {
        guard let blob = Data(base64Encoded: base64) else { return "SHA256:?" }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        return "SHA256:" + digest.replacingOccurrences(of: "=", with: "")
    }
}

/// known_hosts 中查到的一筆紀錄
public struct KnownHostEntry: Sendable, Hashable {
    public enum Marker: String, Sendable { case revoked = "@revoked", certAuthority = "@cert-authority" }
    public let marker: Marker?
    public let key: HostKey
    /// 來源檔案（使用者的 known_hosts 或 App 自有清單）
    public let source: URL
}

/// §3.4 判定結果（以伺服器實際提出的 key 類型為準）
public enum HostKeyEvaluation: Sendable, Equatable {
    /// 同類型、內容相同
    case known
    /// 同類型、內容不同 → 拒絕，不提供「仍要連線」
    case mismatch
    /// 沒有同類型的紀錄；`otherKnownTypes` 非空時須附加「此主機已有其他類型的已知金鑰」警告
    case unknown(otherKnownTypes: [String])
    /// 此 key 被標記為 @revoked → 拒絕
    case revoked
}

/// 使用者需要確認的未知 host key
public struct HostKeyChallenge: Sendable, Equatable {
    public let alias: String
    /// known_hosts 的主機樣式：22 port 為 `host`，其他為 `[host]:port`
    public let hostPattern: String
    public let key: HostKey
    public let otherKnownTypes: [String]
}

public enum HostKeyError: Error, Equatable, Sendable, LocalizedError {
    case unknown(HostKeyChallenge)
    case mismatch(alias: String, key: HostKey)
    case revoked(alias: String, key: HostKey)
    case refusedToWrite(path: String)

    public var errorDescription: String? {
        switch self {
        case let .unknown(c):
            let warning = c.otherKnownTypes.isEmpty ? "" : "此主機已有其他類型的已知金鑰（\(c.otherKnownTypes.joined(separator: "、"))）。"
            return "無法確認主機「\(c.alias)」的身分。\(warning)\(c.key.keyType) 金鑰指紋為 \(c.key.fingerprintSHA256)。"
        case let .mismatch(alias, key):
            return "警告：主機「\(alias)」的 \(key.keyType) 金鑰與已知紀錄不符（目前指紋 \(key.fingerprintSHA256)），可能遭到中間人攻擊，已拒絕連線。"
        case let .revoked(alias, key):
            return "主機「\(alias)」的金鑰已被撤銷（\(key.fingerprintSHA256)），已拒絕連線。"
        case let .refusedToWrite(path):
            return "拒絕寫入信任清單：\(path) 位於 ~/.ssh 之下或為使用者的 known_hosts"
        }
    }
}

/// Host key 驗證（ADR-5）：讀取使用者 known_hosts（唯讀）＋App 自有信任清單；只寫入 App 自有清單。
public struct HostKeyVerifier: Sendable {
    /// App 自有信任清單（OpenSSH known_hosts 格式）
    public let appTrustStore: URL
    /// 用來判斷 `~/.ssh` 的位置（防止寫入）
    public let homeDirectory: URL
    public let sshKeygen: URL
    public let runner: any ProcessRunner

    static let log = RemoteKitLog.logger("HostKeyVerifier")

    public init(appTrustStore: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                sshKeygen: URL = URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                runner: any ProcessRunner = SystemProcessRunner()) {
        self.appTrustStore = appTrustStore
        self.homeDirectory = homeDirectory
        self.sshKeygen = sshKeygen
        self.runner = runner
    }

    /// `~/Library/Application Support/RemoteFinder/known_hosts`
    public static func standard() -> HostKeyVerifier {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HostKeyVerifier(appTrustStore: support.appendingPathComponent("RemoteFinder/known_hosts"))
    }

    public static func hostPattern(hostname: String, port: Int) -> String {
        port == 22 ? hostname : "[\(hostname)]:\(port)"
    }

    /// 以 `ssh-keygen -F` 查詢（唯讀，支援雜湊過的項目）：profile 的 known_hosts 檔＋App 自有清單
    public func knownEntries(for profile: HostProfile) async throws -> [KnownHostEntry] {
        let pattern = Self.hostPattern(hostname: profile.hostname, port: profile.port)
        var files = profile.knownHostsFiles
        if FileManager.default.fileExists(atPath: appTrustStore.path) { files.append(appTrustStore) }
        var entries: [KnownHostEntry] = []
        for file in files {
            let output = try await runner.run(sshKeygen, arguments: ["-F", pattern, "-f", file.path], timeout: .seconds(10))
            // 找不到時結束碼非 0，不是錯誤
            guard output.status == 0 else { continue }
            entries += Self.parseLookup(output.stdoutString, source: file)
        }
        return entries
    }

    static func parseLookup(_ text: String, source: URL) -> [KnownHostEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            var fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            var marker: KnownHostEntry.Marker?
            if let first = fields.first, first.hasPrefix("@") {
                marker = KnownHostEntry.Marker(rawValue: first)
                fields.removeFirst()
                if marker == nil { return nil } // 不認得的 marker 一律忽略
            }
            guard fields.count >= 3 else { return nil }
            return KnownHostEntry(marker: marker, key: HostKey(keyType: fields[1], base64: fields[2]), source: source)
        }
    }

    /// §3.4 判定規則
    public static func evaluate(_ offered: HostKey, against entries: [KnownHostEntry]) -> HostKeyEvaluation {
        if entries.contains(where: { $0.marker == .revoked && $0.key == offered }) { return .revoked }
        let plain = entries.filter { $0.marker == nil }
        let sameType = plain.filter { $0.key.keyType == offered.keyType }
        if sameType.contains(where: { $0.key == offered }) { return .known }
        if !sameType.isEmpty { return .mismatch }
        return .unknown(otherKnownTypes: Array(Set(plain.map(\.key.keyType))).sorted())
    }

    /// 使用者確認指紋後，寫入 App 自有信任清單。**永不寫入 `~/.ssh/`。**
    public func trust(_ challenge: HostKeyChallenge, knownHostsFiles: [URL] = []) throws {
        let target = appTrustStore.standardizedFileURL.resolvingSymlinksInPath()
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let isUnderSSH = target.path == sshDir.path || target.path.hasPrefix(sshDir.path + "/")
        let isUserFile = knownHostsFiles.contains { $0.standardizedFileURL.resolvingSymlinksInPath() == target }
        guard !isUnderSSH, !isUserFile else { throw HostKeyError.refusedToWrite(path: appTrustStore.path) }

        let fm = FileManager.default
        try fm.createDirectory(at: appTrustStore.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: appTrustStore.path) {
            fm.createFile(atPath: appTrustStore.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: appTrustStore)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(challenge.hostPattern) \(challenge.key.openSSHString)\n".utf8))
        Self.log.info("已信任 \(challenge.alias, privacy: .public) 的 \(challenge.key.keyType, privacy: .public) \(challenge.key.fingerprintSHA256, privacy: .public)")
    }
}
