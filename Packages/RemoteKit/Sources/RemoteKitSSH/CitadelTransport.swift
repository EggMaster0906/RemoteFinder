import Citadel
import Crypto
import Darwin
import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSH
import RemoteKitCore
import Synchronization

/// 以 Citadel 0.12.0 實作的 SFTP 傳輸層（ADR-2、ADR-14）
public actor CitadelTransport: SFTPTransport {
    public struct Configuration: Sendable {
        /// 每筆 read／write 的大小
        public var chunkSize: UInt32 = 32 * 1024
        /// 同一 handle 同時在途的請求數（Phase 0 實測 16 最佳）
        public var pipelineWindow: Int = 16
        /// 一般操作（realpath、stat、list 等）的截止時間；逾時會關閉連線以解除卡住的請求
        public var operationTimeout: Duration = .seconds(30)
        public var connectTimeout: Duration = .seconds(15)
        public init() {}
    }

    private let configuration: Configuration
    private var connectingChannel: (any Channel)?
    private var client: ClientBox?
    private var sftp: SFTPClient?
    private var connectionGeneration = 0
    private var alias = ""
    private static let log = RemoteKitLog.logger("CitadelTransport")
    /// Citadel 內建 swift-log 訊息一律丟棄，改以 os.Logger 記錄
    private static let quietLogger = Logging.Logger(label: "com.eggmaster.RemoteFinder.citadel") { _ in SwiftLogNoOpLogHandler() }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: 連線

    public func connect(_ profile: HostProfile, verifier: HostKeyVerifier) async throws {
        connectionGeneration += 1
        let generation = connectionGeneration
        await closeConnection()
        try checkConnectionAttempt(generation)
        alias = profile.alias
        let keys = try Self.loadKeys(profile)
        let entries = try await verifier.knownEntries(for: profile)
        let validator = HostKeyValidator(alias: profile.alias,
                                         hostPattern: HostKeyVerifier.hostPattern(hostname: profile.hostname, port: profile.port),
                                         entries: entries)
        // 握手與認證由 Citadel 內建的 10 秒 loginTimeout 限制（ClientSession.swift:172）
        let box = try await connectTryingEachKey(profile, keys: keys, validator: validator, generation: generation)
        do {
            try checkConnectionAttempt(generation)
        } catch {
            if generation == connectionGeneration { connectingChannel = nil }
            try? await box.client.close()
            throw error
        }
        client = box
        connectingChannel = nil
        let quiet = Self.quietLogger
        do {
            // openSFTP 沒有等待 VERSION 的截止時間，納入 perform 的逾時機制
            let opened = try await perform("開啟 SFTP", .root(profile.platform)) { try await box.client.openSFTP(logger: quiet) }
            try checkConnectionAttempt(generation)
            sftp = opened
        } catch {
            if generation == connectionGeneration { await closeConnection() }
            if error is CancellationError { throw error }
            throw TransportError.connectionFailed(host: profile.hostname, message: "無法開啟 SFTP：\(error.localizedDescription)")
        }
    }

    private func checkConnectionAttempt(_ generation: Int) throws {
        guard generation == connectionGeneration else { throw CancellationError() }
        try Task.checkCancellation()
    }

    /// Citadel 的認證 delegate 只會被詢問一次（`SSHAuthenticationMethod` 內部的 implementations 用完即失敗），
    /// 無法在同一條連線依序嘗試多把私鑰，因此每把私鑰各建立一次連線。
    private func connectTryingEachKey(_ profile: HostProfile, keys: [LoadedKey],
                                      validator: HostKeyValidator, generation: Int) async throws -> ClientBox {
        let seconds = Int64(configuration.connectTimeout.components.seconds)
        for key in keys {
            try checkConnectionAttempt(generation)
            Self.log.info("連線 \(profile.alias, privacy: .public)（\(profile.hostname, privacy: .public):\(profile.port)），私鑰：\(key.url.path, privacy: .public)")
            do {
                let settings = SSHClientSettings(
                    host: profile.hostname, port: profile.port,
                    authenticationMethod: { .ed25519(username: profile.user, privateKey: key.key) },
                    hostKeyValidator: .custom(validator))
                return try await openSSH(settings, timeout: .seconds(seconds), generation: generation)
            } catch {
                try checkConnectionAttempt(generation)
                if let hostKeyError = validator.failure { throw hostKeyError }
                if let e = error as? SSHClientError,
                   e == .allAuthenticationOptionsFailed || e == .unsupportedPrivateKeyAuthentication {
                    Self.log.info("私鑰被拒：\(key.url.path, privacy: .public)")
                    continue
                }
                throw TransportError.connectionFailed(host: profile.hostname, message: String(describing: error))
            }
        }
        throw TransportError.authenticationFailed(alias: profile.alias)
    }

    /// 先持有 TCP channel，再交給 Citadel 握手，斷線或驗證失敗時才能關閉尚未取得 SSHClient 的 socket。
    private func openSSH(_ settings: SSHClientSettings, timeout: TimeAmount, generation: Int) async throws -> ClientBox {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.autoRead, value: false)
            .channelOption(ChannelOptions.socket(IPPROTO_TCP, TCP_NODELAY), value: 1)
            .channelInitializer { $0.pipeline.addHandler(EnableReadsOnSSHWrite()) }
            .connect(host: settings.host, port: settings.port).get()
        do {
            try checkConnectionAttempt(generation)
            connectingChannel = channel
            // 0.12.0 的 connect(on:settings:) 以 syncOperations 安裝 handler，必須在 channel 的 event loop 上呼叫。
            return try await withTaskExecutorPreference(EventLoopTaskExecutor(channel.eventLoop)) {
                ClientBox(try await SSHClient.connect(on: channel, settings: settings))
            }
        } catch {
            if connectingChannel === channel { connectingChannel = nil }
            try? await channel.close()
            throw error
        }
    }

    public func disconnect() async {
        connectionGeneration += 1
        await closeConnection()
    }

    private func closeConnection() async {
        let pending = connectingChannel
        let old = client
        connectingChannel = nil
        client = nil
        sftp = nil
        if let pending { try? await pending.close() }
        if let old { try? await old.client.close() }
    }

    private struct LoadedKey { let url: URL; let key: Curve25519.Signing.PrivateKey }

    /// Citadel 0.12.0：`Curve25519.Signing.PrivateKey(sshEd25519:)` 讀 OpenSSH 格式私鑰。log 只記錄路徑。
    private static func loadKeys(_ profile: HostProfile) throws -> [LoadedKey] {
        let keys = profile.identityFiles.compactMap { url -> LoadedKey? in
            guard let data = try? Data(contentsOf: url),
                  let key = try? Curve25519.Signing.PrivateKey(sshEd25519: data) else {
                log.debug("略過無法讀取為 ed25519（或有 passphrase）的私鑰：\(url.path, privacy: .public)")
                return nil
            }
            return LoadedKey(url: url, key: key)
        }
        guard !keys.isEmpty else {
            throw TransportError.noUsablePrivateKey(alias: profile.alias, triedPaths: profile.identityFiles.map(\.path))
        }
        return keys
    }

    // MARK: 基本操作

    private func requireSFTP() throws -> SFTPClient {
        guard let sftp, sftp.isActive else { throw TransportError.notConnected }
        return sftp
    }

    /// 送出前嚴格驗證 UTF-8（ADR-14）
    private func encode(_ path: RemotePath) throws -> String {
        guard let s = path.sftpString else { throw TransportError.pathNotEncodable(path.displayString) }
        return s
    }

    public func realpath(_ path: RemotePath) async throws -> RemotePath {
        let sftp = try requireSFTP()
        let s = try encode(path)
        let result = try await perform("解析路徑", path) { try await sftp.getRealPath(atPath: s) }
        return try parseServerPath(result, platform: path.platform)
    }

    private func parseServerPath(_ s: String, platform: HostPlatform) throws -> RemotePath {
        guard !containsReplacementCharacter(s) else { throw TransportError.pathNotEncodable(s) }
        let resolvedPlatform = platform == .unknown ? HostPlatform.detect(fromRealpath: s) : platform
        do {
            return try RemotePath(sftpString: s, platform: resolvedPlatform)
        } catch {
            throw TransportError.invalidResponse("realpath 回傳 \(s)")
        }
    }

    public func listDirectory(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        guard let box = client else { throw TransportError.notConnected }
        let s = try encode(path)
        let quiet = Self.quietLogger
        // Citadel 的 listDirectory 會反覆 realpath 且不關閉目錄 handle：
        // 1) 先自行 realpath 並檢查替代字元；2) 用短生命週期的 SFTP 子通道，關閉通道即回收 handle。
        let names = try await perform("列出資料夾", path) {
            try await box.client.withSFTP(logger: quiet) { listing in
                let resolved = try await listing.getRealPath(atPath: s)
                guard !containsReplacementCharacter(resolved) else { throw TransportError.pathNotEncodable(resolved) }
                return try await listing.listDirectory(atPath: resolved).flatMap(\.components)
            }
        }
        let base = path.isCurrentDirectory ? try await realpath(path) : path
        return names.compactMap { component in
            let filename = component.filename
            guard filename != ".", filename != ".." else { return nil }
            guard !containsReplacementCharacter(filename), let name = RemoteName(filename) else {
                return .nameUnavailable(displayName: filename)
            }
            return .item(Self.item(at: base.appending(name), attributes: component.attributes, longname: component.longname))
        }
    }

    public func stat(_ path: RemotePath) async throws -> RemoteItem {
        let sftp = try requireSFTP()
        let s = try encode(path)
        let attrs = try await perform("讀取屬性", path) { try await sftp.getAttributes(at: s) }
        return Self.item(at: path, attributes: attrs, longname: nil)
    }

    static func item(at path: RemotePath, attributes: SFTPFileAttributes, longname: String?) -> RemoteItem {
        let kind: RemoteItem.Kind
        if let mode = attributes.permissions {
            kind = RemoteItem.Kind(mode: mode)
        } else {
            switch longname?.first {
            case "d": kind = .directory
            case "l": kind = .symlink
            case "-": kind = .file
            default: kind = .other
            }
        }
        return RemoteItem(path: path, kind: kind, size: attributes.size,
                          modified: attributes.accessModificationTime?.modificationTime,
                          permissions: attributes.permissions)
    }

    public func read(_ path: RemotePath, offset: UInt64, length: UInt32) async throws -> Data {
        let sftp = try requireSFTP()
        let s = try encode(path)
        return try await perform("讀取檔案", path) {
            try await sftp.withFile(filePath: s, flags: .read) { file in
                var buffer = try await file.read(from: offset, length: length)
                return Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
            }
        }
    }

    public func makeDirectory(_ path: RemotePath) async throws {
        let sftp = try requireSFTP()
        let s = try encode(path)
        try await perform("建立資料夾", path) { try await sftp.createDirectory(atPath: s) }
    }

    public func rename(_ from: RemotePath, to: RemotePath) async throws {
        let sftp = try requireSFTP()
        let a = try encode(from), b = try encode(to)
        try await perform("重新命名", from) { try await sftp.rename(at: a, to: b) }
    }

    public func removeFile(_ path: RemotePath) async throws {
        let sftp = try requireSFTP()
        let s = try encode(path)
        try await perform("刪除檔案", path) { try await sftp.remove(at: s) }
    }

    public func removeDirectory(_ path: RemotePath) async throws {
        let sftp = try requireSFTP()
        let s = try encode(path)
        try await perform("刪除資料夾", path) { try await sftp.rmdir(at: s) }
    }

    // MARK: 傳輸

    public func download(_ path: RemotePath, to local: URL, progress: @Sendable (UInt64) -> Void) async throws {
        let sftp = try requireSFTP()
        let s = try encode(path)
        let chunk = UInt64(configuration.chunkSize)
        let window = configuration.pipelineWindow
        let size = try await perform("讀取屬性", path) { try await sftp.getAttributes(at: s) }.size ?? 0
        let file = try await perform("開啟檔案", path) { FileBox(try await sftp.openFile(filePath: s, flags: .read)) }

        guard FileManager.default.createFile(atPath: local.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: local) else {
            try? await file.file.close()
            throw TransportError.localFile(path: local.path, message: "無法建立檔案")
        }
        do {
            var written: UInt64 = 0
            // 1) 已知大小的範圍：同一 handle 維持 window 筆在途 read
            try await withThrowingTaskGroup(of: (UInt64, [UInt8]).self) { group in
                var next: UInt64 = 0
                func schedule() {
                    guard next < size else { return }
                    let offset = next, want = min(chunk, size - next)
                    next += want
                    group.addTask { (offset, try await file.readFully(offset: offset, length: want)) }
                }
                for _ in 0..<window { schedule() }
                while let (offset, bytes) = try await group.next() {
                    try Task.checkCancellation()
                    try handle.seek(toOffset: offset)
                    try handle.write(contentsOf: bytes)
                    written += UInt64(bytes.count)
                    progress(written)
                    schedule()
                }
            }
            // 2) 檔案在下載期間變大：逐筆讀到 EOF
            var offset = size
            while true {
                try Task.checkCancellation()
                let bytes = try await file.readFully(offset: offset, length: chunk)
                guard !bytes.isEmpty else { break }
                try handle.seek(toOffset: offset)
                try handle.write(contentsOf: bytes)
                offset += UInt64(bytes.count)
                written += UInt64(bytes.count)
                progress(written)
            }
            try handle.close()
            try? await file.file.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: local)
            try? await file.file.close()
            throw mapError(error, path)
        }
    }

    public func upload(_ local: URL, to path: RemotePath, progress: @Sendable (UInt64) -> Void) async throws {
        let sftp = try requireSFTP()
        let s = try encode(path)
        let chunk = Int(configuration.chunkSize)
        let window = configuration.pipelineWindow
        guard let handle = try? FileHandle(forReadingFrom: local) else {
            throw TransportError.localFile(path: local.path, message: "無法開啟檔案")
        }
        defer { try? handle.close() }
        let file = try await perform("開啟檔案", path) {
            FileBox(try await sftp.openFile(filePath: s, flags: [.write, .create, .truncate]))
        }
        do {
            var sent: UInt64 = 0
            try await withThrowingTaskGroup(of: Int.self) { group in
                var offset: UInt64 = 0
                var inFlight = 0
                var eof = false
                func schedule() throws {
                    guard !eof else { return }
                    guard let data = try handle.read(upToCount: chunk), !data.isEmpty else { eof = true; return }
                    let at = offset
                    offset += UInt64(data.count)
                    inFlight += 1
                    group.addTask {
                        try await file.file.write(ByteBuffer(bytes: data), at: at)
                        return data.count
                    }
                }
                for _ in 0..<window { try schedule() }
                while inFlight > 0, let count = try await group.next() {
                    inFlight -= 1
                    try Task.checkCancellation()
                    sent += UInt64(count)
                    progress(sent)
                    try schedule()
                }
            }
            try await file.file.close()
        } catch {
            try? await file.file.close()
            throw mapError(error, path)
        }
    }

    // MARK: 逾時與錯誤

    /// 執行一般操作：加上截止時間並轉換錯誤。
    /// Citadel 的請求無法取消；逾時時關閉 SSH 連線，等待中的請求會以 connectionClosed 失敗。
    private func perform<T: Sendable>(_ operation: String, _ path: RemotePath,
                                      _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let timeout = configuration.operationTimeout
        let box = client
        let alias = alias
        let timedOut = Mutex(false)
        do {
            let value = try await withThrowingTaskGroup(of: T?.self) { group in
                group.addTask { try await body() }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    timedOut.withLock { $0 = true }
                    try? await box?.client.close()
                    return nil
                }
                defer { group.cancelAll() }
                while let result = try await group.next() {
                    if let value = result { return value }
                }
                throw TransportError.timedOut(operation: operation)
            }
            if timedOut.withLock({ $0 }) { throw TransportError.timedOut(operation: operation) }
            return value
        } catch {
            if timedOut.withLock({ $0 }) {
                Self.log.error("\(operation, privacy: .public)逾時，已關閉連線：\(alias, privacy: .public)")
                if client === box {
                    client = nil
                    sftp = nil
                }
                throw TransportError.timedOut(operation: operation)
            }
            throw mapError(error, path)
        }
    }

    private func mapError(_ error: any Error, _ path: RemotePath) -> any Error {
        if error is TransportError || error is CancellationError { return error }
        let display = path.displayString
        if let status = error as? SFTPMessage.Status {
            switch status.errorCode {
            case .noSuchFile: return TransportError.noSuchFile(display)
            case .permissionDenied: return TransportError.permissionDenied(display)
            case .noConnection, .connectionLost: return TransportError.connectionLost
            case .unsupportedOperation: return TransportError.unsupported(display)
            default: return TransportError.operationFailed(path: display, message: status.message)
            }
        }
        if let sftpError = error as? SFTPError {
            switch sftpError {
            case .connectionClosed, .missingResponse: return TransportError.connectionLost
            case .fileHandleInvalid: return TransportError.operationFailed(path: display, message: "檔案 handle 已失效")
            default: return TransportError.invalidResponse(String(describing: sftpError))
            }
        }
        if let channelError = error as? ChannelError {
            switch channelError {
            case .ioOnClosedChannel, .alreadyClosed, .eof, .outputClosed, .inputClosed:
                return TransportError.connectionLost
            default: return TransportError.operationFailed(path: display, message: String(describing: channelError))
            }
        }
        return TransportError.operationFailed(path: display, message: String(describing: error))
    }
}

// MARK: - 內部型別

private final class EventLoopTaskExecutor: TaskExecutor {
    let eventLoop: any EventLoop

    init(_ eventLoop: any EventLoop) { self.eventLoop = eventLoop }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        eventLoop.execute { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Citadel 在 TCP 連上後才安裝 SSH handler。等它送出識別訊息再讀取，避免提早丟掉伺服器的訊息。
private final class EnableReadsOnSSHWrite: ChannelOutboundHandler, RemovableChannelHandler, Sendable {
    typealias OutboundIn = ByteBuffer

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
        _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
        context.pipeline.removeHandler(self, promise: nil)
    }
}

/// SSHClient 不是 Sendable。只由 CitadelTransport（actor）持有；交給子工作時只呼叫執行緒安全的 NIO 操作。
final class ClientBox: @unchecked Sendable {
    let client: SSHClient
    init(_ client: SSHClient) { self.client = client }
}

/// SFTPFile 不是 Sendable。並行 read／write 只讀取不變的 handle 並各自帶 offset（回應依 request ID 配對）；
/// close() 一律在所有在途請求結束後才呼叫。
final class FileBox: @unchecked Sendable {
    let file: SFTPFile
    init(_ file: SFTPFile) { self.file = file }

    /// 讀滿 length 或遇到 EOF（處理伺服器的短回覆）
    func readFully(offset: UInt64, length: UInt64) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(length))
        while UInt64(bytes.count) < length {
            var buffer = try await file.read(from: offset + UInt64(bytes.count), length: UInt32(length) - UInt32(bytes.count))
            guard buffer.readableBytes > 0, let chunk = buffer.readBytes(length: buffer.readableBytes) else { break }
            bytes += chunk
        }
        return bytes
    }
}

/// 在 NIO event loop 上同步呼叫：只做記憶體內比對（known_hosts 已在連線前查好）。
/// **永不 acceptAnything。**
final class HostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let alias: String
    let hostPattern: String
    let entries: [KnownHostEntry]
    private let failureBox = Mutex<HostKeyError?>(nil)

    init(alias: String, hostPattern: String, entries: [KnownHostEntry]) {
        self.alias = alias
        self.hostPattern = hostPattern
        self.entries = entries
    }

    var failure: HostKeyError? { failureBox.withLock { $0 } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard let key = HostKey(openSSH: String(openSSHPublicKey: hostKey)) else {
            validationCompletePromise.fail(TransportError.invalidResponse("無法解析 host key"))
            return
        }
        let error: HostKeyError?
        switch HostKeyVerifier.evaluate(key, against: entries) {
        case .known: error = nil
        case .mismatch: error = .mismatch(alias: alias, key: key)
        case .revoked: error = .revoked(alias: alias, key: key)
        case let .unknown(others):
            error = .unknown(HostKeyChallenge(alias: alias, hostPattern: hostPattern, key: key, otherKnownTypes: others))
        }
        if let error {
            failureBox.withLock { $0 = error }
            validationCompletePromise.fail(error)
        } else {
            validationCompletePromise.succeed(())
        }
    }
}
