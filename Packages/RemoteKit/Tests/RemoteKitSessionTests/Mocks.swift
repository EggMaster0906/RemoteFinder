import Foundation
import RemoteKitCore
import RemoteKitSSH
import Synchronization
@testable import RemoteKitSession

/// 依腳本回應的假 transport
actor MockTransport: SFTPTransport {
    enum Write: Equatable {
        case create(RemotePath), rename(RemotePath, RemotePath), unlink(RemotePath), rmdir(RemotePath)
    }

    private(set) var writes: [Write] = []
    private var resolvedPaths: [RemotePath: RemotePath] = [:]
    private var rejectedRenames: Set<RemotePath> = []

    func setRealpath(_ path: RemotePath, to target: RemotePath) { resolvedPaths[path] = target }
    func rejectRename(to path: RemotePath) { rejectedRenames.insert(path) }

    var connectResults: [Result<Void, any Error>] = []
    var home: RemotePath
    private var realpathError: TransportError?
    var statErrors: [any Error] = []
    private var heldStatPath: RemotePath?
    private var heldStat: CheckedContinuation<Void, Never>?
    var isStatWaiting: Bool { heldStat != nil }
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private(set) var statCount = 0
    /// 各路徑的列表結果；未設定的路徑回傳空陣列
    var listings: [RemotePath: Result<[RemoteDirectoryEntry], any Error>] = [:]
    private(set) var listedPaths: [RemotePath] = []
    /// 設定後只有這些路徑（與家目錄）是資料夾，其他 stat 回傳「找不到」；nil 表示一律為資料夾
    var directories: Set<RemotePath>?
    /// `read` 的內容；未設定的路徑回傳「找不到」
    var files: [RemotePath: Data] = [:]

    init(home: RemotePath) { self.home = home }

    func script(connect: [Result<Void, any Error>]) { connectResults = connect }
    func failNextStats(_ errors: [any Error]) { statErrors = errors }
    func holdStat(_ path: RemotePath) { heldStatPath = path }
    func releaseStat() {
        heldStatPath = nil
        heldStat?.resume()
        heldStat = nil
    }
    func setHome(_ home: RemotePath) { self.home = home }
    func failRealpath(_ error: TransportError) { realpathError = error }
    func setListing(_ path: RemotePath, _ result: Result<[RemoteDirectoryEntry], any Error>) { listings[path] = result }
    func setDirectories(_ paths: Set<RemotePath>) { directories = paths }
    func setFile(_ path: RemotePath, _ text: String) { files[path] = Data(text.utf8) }

    func connect(_ profile: HostProfile, verifier: HostKeyVerifier) async throws {
        connectCount += 1
        if !connectResults.isEmpty { try connectResults.removeFirst().get() }
    }
    func disconnect() async { disconnectCount += 1 }
    func realpath(_ path: RemotePath) async throws -> RemotePath {
        if let realpathError { throw realpathError }
        return path.isCurrentDirectory ? home : resolvedPaths[path] ?? path
    }
    func stat(_ path: RemotePath) async throws -> RemoteItem {
        statCount += 1
        if path == heldStatPath { await withCheckedContinuation { heldStat = $0 } }
        if !statErrors.isEmpty { throw statErrors.removeFirst() }
        if let directories, path != home, !directories.contains(path) {
            if files[path] != nil { return RemoteItem(path: path, kind: .file, size: nil, modified: nil, permissions: nil) }
            throw TransportError.noSuchFile(path.displayString)
        }
        return RemoteItem(path: path, kind: .directory, size: nil, modified: nil, permissions: nil)
    }
    func listDirectory(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        listedPaths.append(path)
        return try listings[path]?.get() ?? []
    }
    func read(_ path: RemotePath, offset: UInt64, length: UInt32) async throws -> Data {
        guard let data = files[path] else { throw TransportError.noSuchFile(path.displayString) }
        return data
    }
    func download(_ path: RemotePath, to local: URL, progress: @Sendable (UInt64) -> Void) async throws {}
    func upload(_ local: URL, to path: RemotePath, progress: @Sendable (UInt64) -> Void) async throws {}
    func makeDirectory(_ path: RemotePath) async throws { writes.append(.create(path)) }
    func rename(_ from: RemotePath, to: RemotePath) async throws {
        writes.append(.rename(from, to))
        if rejectedRenames.contains(to) { throw TransportError.permissionDenied(to.displayString) }
    }
    func removeFile(_ path: RemotePath) async throws { writes.append(.unlink(path)) }
    func removeDirectory(_ path: RemotePath) async throws { writes.append(.rmdir(path)) }
}

struct StubResolver: HostResolving {
    var result: Result<HostProfile, HostCatalogError>
    func resolve(_ alias: String) async throws -> HostProfile { try result.get() }
}

let testProfile = HostProfile(alias: "test-host", hostname: "192.0.2.5", user: "u", port: 22,
                              identityFiles: [], knownHostsFiles: [])
let posixHome = try! RemotePath(sftpString: "/home/u", platform: .posix)
let windowsHome = try! RemotePath(sftpString: "/C:/Users/admin", platform: .windows)

func testKey() -> HostKey {
    HostKey(keyType: "ssh-ed25519", base64: "AAAAC3NzaC1lZDI1NTE5AAAAIGv8yY0b0xK7bqvL3p2y8hX9wQv1oEw3m5n7k3z3c2xA")
}

/// 記錄所有 sleep 長度，並以極短的真實時間等待
final class SleepRecorder: Sendable {
    let durations = Mutex<[Duration]>([])
    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] d in
            durations.withLock { $0.append(d) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

struct Harness {
    let session: HostSession
    let transport: MockTransport
    let store: InMemoryPlatformStore
    let sleeps: SleepRecorder
    let trustStore: URL

    init(resolver: StubResolver = StubResolver(result: .success(testProfile)), home: RemotePath = posixHome,
         keepalive: Duration = .milliseconds(5)) {
        transport = MockTransport(home: home)
        store = InMemoryPlatformStore()
        sleeps = SleepRecorder()
        trustStore = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteKitSessionTests-\(UUID().uuidString)/known_hosts")
        var config = HostSession.Configuration()
        config.keepaliveInterval = keepalive
        config.reconnectBaseDelay = .milliseconds(1)
        config.sleep = sleeps.sleep
        session = HostSession(alias: "test-host", resolver: resolver,
                              verifier: HostKeyVerifier(appTrustStore: trustStore, homeDirectory: trustStore.deletingLastPathComponent()),
                              transport: transport, platformStore: store, configuration: config)
    }

    /// 收集狀態直到符合條件（逾時則回傳目前收到的）
    func states(until predicate: @escaping @Sendable (SessionState) -> Bool, timeout: Duration = .seconds(3)) async -> [SessionState] {
        let stream = await session.states()
        return await withTaskGroup(of: [SessionState]?.self) { group in
            group.addTask {
                var seen: [SessionState] = []
                for await s in stream {
                    seen.append(s)
                    if predicate(s) { return seen }
                }
                return seen
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next()!
            group.cancelAll()
            return first ?? []
        }
    }
}

/// 輪詢直到條件成立或逾時
func eventually(timeout: Duration = .seconds(3), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}
