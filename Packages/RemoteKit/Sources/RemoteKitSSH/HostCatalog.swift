import Darwin
import Foundation
import RemoteKitCore

public enum HostCatalogError: Error, Equatable, Sendable, LocalizedError {
    case invalidAlias(String)
    case sshConfigFailed(alias: String, status: Int32, message: String)
    case missingField(alias: String, field: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidAlias(a): "主機名稱不合法：\(a)"
        case let .sshConfigFailed(a, status, message):
            "無法解析主機「\(a)」的 SSH 設定（ssh -G 結束碼 \(status)）：\(message)"
        case let .missingField(a, field): "主機「\(a)」的 SSH 設定缺少 \(field)"
        }
    }
}

/// 主機清單（ADR-4）：掃描 ssh_config 取得 alias，連線時以 `ssh -G` 解析。
/// 不自行實作完整 config parser；`ssh -G` 失敗時直接報錯，不 fallback。
public struct HostCatalog: Sendable {
    /// 要掃描的設定檔
    public let configFile: URL
    /// 傳給 `ssh -F` 的設定檔；nil 表示使用 ssh 預設（`~/.ssh/config` 與系統設定）
    public let explicitConfigFile: URL?
    /// 相對路徑 `Include` 的基準（使用者設定為 `~/.ssh`）
    public let sshDirectory: URL
    /// 展開 `~` 用
    public let homeDirectory: URL
    public let sshExecutable: URL
    public let runner: any ProcessRunner

    static let log = RemoteKitLog.logger("HostCatalog")

    /// 使用者自己的 `~/.ssh/config`
    public static func user(runner: any ProcessRunner = SystemProcessRunner()) -> HostCatalog {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let ssh = home.appendingPathComponent(".ssh", isDirectory: true)
        return HostCatalog(configFile: ssh.appendingPathComponent("config"), explicitConfigFile: nil,
                           sshDirectory: ssh, homeDirectory: home, runner: runner)
    }

    /// 指定設定檔（測試、Docker sshd）；`ssh -G` 會加上 `-F <configFile>`
    public static func explicit(configFile: URL, runner: any ProcessRunner = SystemProcessRunner()) -> HostCatalog {
        HostCatalog(configFile: configFile, explicitConfigFile: configFile,
                    sshDirectory: configFile.deletingLastPathComponent(),
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser, runner: runner)
    }

    public init(configFile: URL, explicitConfigFile: URL?, sshDirectory: URL, homeDirectory: URL,
                sshExecutable: URL = URL(fileURLWithPath: "/usr/bin/ssh"), runner: any ProcessRunner) {
        self.configFile = configFile
        self.explicitConfigFile = explicitConfigFile
        self.sshDirectory = sshDirectory
        self.homeDirectory = homeDirectory
        self.sshExecutable = sshExecutable
        self.runner = runner
    }

    // MARK: alias 掃描

    /// 取出所有不含萬用字元（`*`、`?`、`!`）的 Host alias，依出現順序、去重。設定檔不存在時回傳空陣列。
    public func aliases() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        var visited = Set<String>()
        scan(configFile, depth: 0, visited: &visited) { alias in
            if seen.insert(alias).inserted { result.append(alias) }
        }
        return result
    }

    private func scan(_ file: URL, depth: Int, visited: inout Set<String>, emit: (String) -> Void) {
        // OpenSSH 的 Include 深度上限為 16
        guard depth <= 16 else { return }
        let key = file.standardizedFileURL.path
        guard visited.insert(key).inserted,
              let data = FileManager.default.contents(atPath: key) else { return }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            guard let (keyword, args) = HostCatalog.splitDirective(String(line)) else { continue }
            switch keyword {
            case "host":
                for pattern in args where !pattern.contains(where: { "*?!".contains($0) }) {
                    emit(pattern)
                }
            case "include":
                for pattern in args {
                    for included in expandInclude(pattern) {
                        scan(included, depth: depth + 1, visited: &visited, emit: emit)
                    }
                }
            default:
                continue
            }
        }
    }

    /// 拆成小寫 keyword 與參數。支援 `Key value`、`Key=value`、`Key = value` 與雙引號。
    static func splitDirective(_ line: String) -> (String, [String])? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        guard let sep = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else {
            return (trimmed.lowercased(), [])
        }
        let keyword = trimmed[..<sep].lowercased()
        var rest = trimmed[sep...].drop(while: { $0 == " " || $0 == "\t" })
        if rest.first == "=" { rest = rest.dropFirst() }
        return (keyword, tokenize(String(rest)))
    }

    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var hasToken = false
        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
                hasToken = true
            } else if (ch == " " || ch == "\t") && !inQuotes {
                if hasToken { tokens.append(current); current = ""; hasToken = false }
            } else if ch == "#" && !inQuotes && !hasToken {
                break // 行尾註解
            } else {
                current.append(ch)
                hasToken = true
            }
        }
        if hasToken { tokens.append(current) }
        return tokens
    }

    private func expandInclude(_ pattern: String) -> [URL] {
        var path = expandTilde(pattern)
        if !path.hasPrefix("/") { path = sshDirectory.appendingPathComponent(path).path }
        var g = glob_t()
        defer { globfree(&g) }
        guard glob(path, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_matchc)).compactMap { i in
            g.gl_pathv[i].map { URL(fileURLWithPath: String(cString: $0)) }
        }
    }

    func expandTilde(_ path: String) -> String {
        if path == "~" { return homeDirectory.path }
        if path.hasPrefix("~/") { return homeDirectory.path + String(path.dropFirst(1)) }
        return path
    }

    // MARK: ssh -G

    /// 以 `ssh -G <alias>` 解析連線設定
    public func resolve(_ alias: String) async throws -> HostProfile {
        guard HostCatalog.isValidAlias(alias) else { throw HostCatalogError.invalidAlias(alias) }
        var args: [String] = []
        if let explicitConfigFile { args += ["-F", explicitConfigFile.path] }
        args += ["-G", alias]
        let output = try await runner.run(sshExecutable, arguments: args, timeout: .seconds(10))
        guard output.status == 0 else {
            Self.log.error("ssh -G 失敗：\(alias, privacy: .public) status=\(output.status)")
            throw HostCatalogError.sshConfigFailed(alias: alias, status: output.status,
                                                   message: output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try parseResolved(output.stdoutString, alias: alias) { FileManager.default.fileExists(atPath: $0) }
    }

    /// 解析 `ssh -G` 輸出；`fileExists` 可注入以便測試
    func parseResolved(_ text: String, alias: String, fileExists: (String) -> Bool) throws -> HostProfile {
        var single: [String: String] = [:]
        var identities: [String] = []
        var knownHosts: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "identityfile": identities.append(parts[1])
            case "userknownhostsfile": knownHosts += HostCatalog.tokenize(parts[1])
            default: single[parts[0]] = parts[1]
            }
        }
        guard let hostname = single["hostname"] else { throw HostCatalogError.missingField(alias: alias, field: "hostname") }
        guard let user = single["user"] else { throw HostCatalogError.missingField(alias: alias, field: "user") }
        guard let port = single["port"].flatMap(Int.init) else { throw HostCatalogError.missingField(alias: alias, field: "port") }
        func existing(_ paths: [String]) -> [URL] {
            var seen = Set<String>()
            return paths.map(expandTilde).filter { fileExists($0) && seen.insert($0).inserted }
                .map { URL(fileURLWithPath: $0) }
        }
        return HostProfile(alias: alias, hostname: hostname, user: user, port: port,
                           identityFiles: existing(identities), knownHostsFiles: existing(knownHosts))
    }

    /// 防止 alias 被當成 ssh 選項（例如 `-oProxyCommand=...`）
    static func isValidAlias(_ alias: String) -> Bool {
        !alias.isEmpty && !alias.hasPrefix("-")
            && !alias.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }
    }
}
