import Citadel
import Crypto
import Foundation
import NIOCore
import NIOSSH

// Phase 0 S1 丟棄式 CLI：驗證 Citadel 0.12.0 對 Docker sshd / linux-host / windows-host 的相容性。
//
// 用法：spike-cli [-F <ssh_config>] <alias> <指令> [參數]
//   info                 realpath(".")、平台判斷、列出家目錄
//   ls <path>            列出目錄（顯示原始 longname）
//   stat <path>          檔案屬性
//   realpath <path>      解析路徑
//   get <remote> <local> 下載（一次一個 read 請求）
//   getp <remote> <local> [window] 並行 read 下載（pipelining，預設 16）
//   put <local> <remote> 上傳
//   mkdir <path>         建立資料夾
//   hostkey              只連線並回報伺服器提出的 host key 與判定
//   cleanup [--dry-run]  清除該主機的 spike 暫存資料夾（白名單寫死，需使用者事先同意）

let usage = "用法：spike-cli [-F <ssh_config>] <alias> <info|ls|stat|realpath|get|getp|put|mkdir|hostkey|cleanup> [參數]"

var args = Array(CommandLine.arguments.dropFirst())
var configFile: String?
if args.first == "-F", args.count >= 2 {
    configFile = args[1]
    args.removeFirst(2)
}
guard args.count >= 2 else {
    print(usage)
    exit(2)
}
let alias = args[0]
let command = args[1]
let rest = Array(args.dropFirst(2))

func log(_ s: String) { print("[spike] \(s)") }

func detectPlatform(_ realpath: String) -> String {
    realpath.range(of: #"^/[A-Za-z]:(/|$)"#, options: .regularExpression) != nil ? "windows" : "posix"
}

func loadEd25519Key(from files: [URL]) throws -> (Curve25519.Signing.PrivateKey, URL) {
    var tried: [String] = []
    for url in files {
        tried.append(url.path)
        guard let data = try? Data(contentsOf: url) else { continue }
        // Citadel 0.12.0：Curve25519.Signing.PrivateKey(sshEd25519:decryptionKey:) 讀 OpenSSH 格式私鑰
        if let key = try? Curve25519.Signing.PrivateKey(sshEd25519: data) {
            return (key, url)
        }
        log("無法以 ed25519 讀取：\(url.path)（不輸出內容）")
    }
    throw SpikeError.noUsableIdentity(tried)
}

func describe(_ attrs: SFTPFileAttributes) -> String {
    var parts: [String] = []
    if let s = attrs.size { parts.append("size=\(s)") }
    if let p = attrs.permissions { parts.append(String(format: "perm=%o", p)) }
    if let t = attrs.accessModificationTime { parts.append("mtime=\(t.modificationTime)") }
    return parts.joined(separator: " ")
}

func download(_ sftp: SFTPClient, remote: String, local: URL) async throws -> UInt64 {
    let file = try await sftp.openFile(filePath: remote, flags: .read)
    FileManager.default.createFile(atPath: local.path, contents: nil)
    let handle = try FileHandle(forWritingTo: local)
    defer { try? handle.close() }
    var offset: UInt64 = 0
    let chunk: UInt32 = 32 * 1024
    while true {
        var buffer = try await file.read(from: offset, length: chunk)
        guard buffer.readableBytes > 0, let bytes = buffer.readBytes(length: buffer.readableBytes) else { break }
        try handle.write(contentsOf: bytes)
        offset += UInt64(bytes.count)
    }
    try await file.close()
    return offset
}

/// SFTPFile 未宣告 Sendable；spike 中以 box 包裝，交給 TaskGroup 並行送出 read 請求
final class UncheckedFile: @unchecked Sendable {
    let file: SFTPFile
    init(_ file: SFTPFile) { self.file = file }
}

/// 同一 handle 上同時維持 `window` 筆在途 read（pipelining），依 offset 寫入
func downloadPipelined(_ sftp: SFTPClient, remote: String, local: URL, window: Int) async throws -> UInt64 {
    let size = try await sftp.getAttributes(at: remote).size ?? 0
    let box = UncheckedFile(try await sftp.openFile(filePath: remote, flags: .read))
    FileManager.default.createFile(atPath: local.path, contents: nil)
    let handle = try FileHandle(forWritingTo: local)
    defer { try? handle.close() }
    let chunk: UInt64 = 32 * 1024
    var nextOffset: UInt64 = 0
    var written: UInt64 = 0

    func readChunk(_ offset: UInt64) async throws -> (UInt64, [UInt8]) {
        var bytes: [UInt8] = []
        let want = min(chunk, size - offset)
        while UInt64(bytes.count) < want {
            var buf = try await box.file.read(from: offset + UInt64(bytes.count), length: UInt32(want) - UInt32(bytes.count))
            guard buf.readableBytes > 0, let b = buf.readBytes(length: buf.readableBytes) else { break } // EOF
            bytes += b
        }
        return (offset, bytes)
    }

    try await withThrowingTaskGroup(of: (UInt64, [UInt8]).self) { group in
        for _ in 0..<window where nextOffset < size {
            let o = nextOffset
            group.addTask { try await readChunk(o) }
            nextOffset += chunk
        }
        while let (offset, bytes) = try await group.next() {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: bytes)
            written += UInt64(bytes.count)
            if nextOffset < size {
                let o = nextOffset
                group.addTask { try await readChunk(o) }
                nextOffset += chunk
            }
        }
    }
    try await box.file.close()
    return written
}

func upload(_ sftp: SFTPClient, local: URL, remote: String) async throws -> UInt64 {
    let file = try await sftp.openFile(filePath: remote, flags: [.write, .create, .truncate])
    let handle = try FileHandle(forReadingFrom: local)
    defer { try? handle.close() }
    var offset: UInt64 = 0
    while let data = try handle.read(upToCount: 32 * 1024), !data.isEmpty {
        try await file.write(ByteBuffer(bytes: data), at: offset)
        offset += UInt64(data.count)
    }
    try await file.close()
    return offset
}

do {
    let host = try resolveHost(alias: alias, configFile: configFile)
    log("alias=\(host.alias) hostname=\(host.hostname) user=\(host.user) port=\(host.port)")
    log("identityfile（存在者）：\(host.identityFiles.map(\.path))")
    log("known_hosts：\(host.knownHostsFiles.map(\.path))，查詢樣式 \(host.knownHostsPattern)")

    let entries = try lookupKnownHosts(pattern: host.knownHostsPattern, files: host.knownHostsFiles)
    log("known_hosts 中的 key 類型：\(entries.map { ($0.marker.map { $0 + " " } ?? "") + $0.keyType })")

    let (privateKey, keyURL) = try loadEd25519Key(from: host.identityFiles)
    log("使用私鑰：\(keyURL.path)")

    let validator = SpikeHostKeyValidator(entries: entries)
    let started = Date()
    let client: SSHClient
    do {
        client = try await SSHClient.connect(
            host: host.hostname,
            port: host.port,
            authenticationMethod: .ed25519(username: host.user, privateKey: privateKey),
            hostKeyValidator: .custom(validator),
            reconnect: .never,
            connectTimeout: .seconds(15)
        )
    } catch {
        if let o = validator.observed.withLock({ $0 }) {
            log("伺服器提出的 host key：\(o.keyType) \(sha256Fingerprint(base64: o.base64)) → \(o.decisionText)")
        }
        throw error
    }
    let o = validator.observed.withLock { $0 }!
    log("伺服器提出的 host key：\(o.keyType) \(sha256Fingerprint(base64: o.base64)) → \(o.decisionText)")
    log(String(format: "SSH 連線完成（%.2fs）", Date().timeIntervalSince(started)))

    if command == "hostkey" {
        try await client.close()
        exit(0)
    }

    let sftp = try await client.openSFTP()
    defer { }

    switch command {
    case "info":
        let home = try await sftp.getRealPath(atPath: ".")
        log("realpath(\".\") = \(home)  → 平台：\(detectPlatform(home))")
        let names = try await sftp.listDirectory(atPath: home)
        let comps = names.flatMap(\.components)
        log("列出 \(home)：\(comps.count) 項（前 20 項）")
        for c in comps.prefix(20) { print("  \(c.longname)") }
    case "ls":
        guard let path = rest.first else { throw SpikeError.usage(usage) }
        let comps = try await sftp.listDirectory(atPath: path).flatMap(\.components)
        log("列出 \(path)：\(comps.count) 項")
        for c in comps.prefix(50) {
            print("  filename=\(c.filename.debugDescription)  longname=\(c.longname)")
        }
    case "stat":
        guard let path = rest.first else { throw SpikeError.usage(usage) }
        log("\(path)：\(describe(try await sftp.getAttributes(at: path)))")
    case "realpath":
        guard let path = rest.first else { throw SpikeError.usage(usage) }
        log("realpath(\(path.debugDescription)) = \(try await sftp.getRealPath(atPath: path))")
    case "get":
        guard rest.count == 2 else { throw SpikeError.usage(usage) }
        let t = Date()
        let n = try await download(sftp, remote: rest[0], local: URL(fileURLWithPath: rest[1]))
        let secs = Date().timeIntervalSince(t)
        log(String(format: "下載 %@ → %@：%llu bytes（%.2fs，%.2f MB/s）", rest[0], rest[1], n, secs, Double(n) / secs / 1_000_000))
    case "getp":
        guard rest.count >= 2 else { throw SpikeError.usage(usage) }
        let window = rest.count > 2 ? Int(rest[2]) ?? 16 : 16
        let t = Date()
        let n = try await downloadPipelined(sftp, remote: rest[0], local: URL(fileURLWithPath: rest[1]), window: window)
        let secs = Date().timeIntervalSince(t)
        log(String(format: "並行下載（window=%d）%@：%llu bytes（%.2fs，%.2f MB/s）", window, rest[0], n, secs, Double(n) / secs / 1_000_000))
    case "put":
        guard rest.count == 2 else { throw SpikeError.usage(usage) }
        let t = Date()
        let n = try await upload(sftp, local: URL(fileURLWithPath: rest[0]), remote: rest[1])
        log(String(format: "上傳 %@ → %@：%llu bytes（%.2fs）", rest[0], rest[1], n, Date().timeIntervalSince(t)))
    case "mkdir":
        guard let path = rest.first else { throw SpikeError.usage(usage) }
        try await sftp.createDirectory(atPath: path)
        log("已建立 \(path)")
    case "cleanup":
        // §7 遠端主機操作規範：只能清除 spike 自己的暫存資料夾。白名單寫死，不接受參數指定路徑。
        let allowed: [String: String] = [
            "linux-host": "/tmp/remotefinder-spike",
            "windows-host": "/C:/Users/admin/AppData/Local/Temp/remotefinder-spike",
        ]
        guard let dir = allowed[alias] else { throw SpikeError.usage("cleanup 只允許：\(allowed.keys.sorted())") }
        let dryRun = rest.contains("--dry-run")
        let comps = try await sftp.listDirectory(atPath: dir).flatMap(\.components)
            .filter { $0.filename != "." && $0.filename != ".." }
        let nonFiles = comps.filter { !$0.longname.hasPrefix("-") }
        guard nonFiles.isEmpty else {
            throw SpikeError.remote("資料夾內有非一般檔案，中止：\(nonFiles.map(\.filename))")
        }
        for c in comps {
            let path = dir + "/" + c.filename   // spike 專用；正式程式一律用 RemotePath
            if dryRun {
                log("[dry-run] 將刪除 \(path)（\(c.attributes.size ?? 0) bytes）")
            } else {
                try await sftp.remove(at: path)
                log("已刪除 \(path)")
            }
        }
        if dryRun {
            log("[dry-run] 將刪除資料夾 \(dir)")
        } else {
            try await sftp.rmdir(at: dir)
            log("已刪除資料夾 \(dir)")
        }
    default:
        throw SpikeError.usage(usage)
    }

    try await sftp.close()
    try await client.close()
} catch {
    print("[spike] 錯誤：\(error)")
    exit(1)
}
