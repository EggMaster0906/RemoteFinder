import Foundation

/// 以 `ssh -G` 取得解析後的連線設定（ADR-4）。不自行解析 ssh_config。
struct ResolvedHost {
    let alias: String
    let hostname: String
    let user: String
    let port: Int
    /// 已展開 `~` 並過濾為實際存在的檔案
    let identityFiles: [URL]
    /// `userknownhostsfile`，已過濾為實際存在的檔案
    let knownHostsFiles: [URL]

    /// ssh-keygen -F 使用的主機樣式：22 port 為 `host`，其他為 `[host]:port`
    var knownHostsPattern: String {
        port == 22 ? hostname : "[\(hostname)]:\(port)"
    }
}

enum SpikeError: Error, CustomStringConvertible {
    case commandFailed(String, Int32, String)
    case missingField(String)
    case noUsableIdentity([String])
    case hostKeyRejected(String)
    case usage(String)
    case remote(String)

    var description: String {
        switch self {
        case let .commandFailed(cmd, code, err): "指令失敗（\(code)）：\(cmd)\n\(err)"
        case let .missingField(f): "ssh -G 輸出缺少欄位：\(f)"
        case let .noUsableIdentity(paths): "找不到可用的 ed25519 私鑰（已嘗試：\(paths.joined(separator: ", "))）"
        case let .hostKeyRejected(reason): "Host key 驗證失敗：\(reason)"
        case let .usage(msg): msg
        case let .remote(msg): "遠端錯誤：\(msg)"
        }
    }
}

func runProcess(_ executable: String, _ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let out = Pipe(), err = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self))
}

func expandTilde(_ path: String) -> String {
    if path == "~" { return NSHomeDirectory() }
    if path.hasPrefix("~/") { return NSHomeDirectory() + String(path.dropFirst(1)) }
    return path
}

func resolveHost(alias: String, configFile: String?) throws -> ResolvedHost {
    var args: [String] = []
    if let configFile { args += ["-F", configFile] }
    args += ["-G", alias]
    let result = try runProcess("/usr/bin/ssh", args)
    guard result.status == 0 else {
        throw SpikeError.commandFailed("ssh -G \(alias)", result.status, result.stderr)
    }
    var single: [String: String] = [:]
    var identities: [String] = []
    var knownHosts: [String] = []
    for line in result.stdout.split(separator: "\n") {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { continue }
        switch parts[0] {
        case "identityfile": identities.append(parts[1])
        case "userknownhostsfile": knownHosts += parts[1].split(separator: " ").map(String.init)
        default: single[parts[0]] = parts[1]
        }
    }
    guard let hostname = single["hostname"] else { throw SpikeError.missingField("hostname") }
    guard let user = single["user"] else { throw SpikeError.missingField("user") }
    guard let port = single["port"].flatMap(Int.init) else { throw SpikeError.missingField("port") }
    let fm = FileManager.default
    let ids = identities.map(expandTilde).filter { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    let khs = knownHosts.map(expandTilde).filter { fm.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    return ResolvedHost(alias: alias, hostname: hostname, user: user, port: port,
                        identityFiles: ids, knownHostsFiles: khs)
}
