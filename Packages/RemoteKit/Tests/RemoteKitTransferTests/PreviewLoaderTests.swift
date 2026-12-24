import Foundation
import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession
import Synchronization
import Testing
@testable import RemoteKitTransfer

/// 以記憶體內的檔案和資料夾模擬 SFTP。
actor FileServerTransport: SFTPTransport {
    struct File { var data: Data; var modified: Date }

    let home = try! RemotePath(sftpString: "/home/u", platform: .posix)
    private(set) var files: [RemotePath: File] = [:]
    private(set) var directories: Set<RemotePath> = []
    private(set) var symlinks: [RemotePath: RemotePath] = [:]
    /// 列目錄時回傳 `.nameUnavailable` 的名稱
    private(set) var unavailableNames: [RemotePath: [String]] = [:]
    private(set) var downloadCount = 0
    private(set) var cancelledDownloads = 0
    private(set) var activeDownloads = 0
    private(set) var maxActiveDownloads = 0
    var statError: (any Error)?
    private var uploadHeld = false
    private var uploadWaiters: [CheckedContinuation<Void, Never>] = []
    private var failPublishing = false

    var waitingUploads: Int { uploadWaiters.count }

    func holdUploads() { uploadHeld = true }

    func releaseUploads() {
        uploadHeld = false
        for waiter in uploadWaiters { waiter.resume() }
        uploadWaiters.removeAll()
    }

    func rejectPublishing() { failPublishing = true }
    /// 設定後 download／listDirectory 拋出此錯誤
    private(set) var downloadError: (any Error)?
    private(set) var listError: [RemotePath: any Error] = [:]
    /// 設定後 download 會等到 `releaseDownloads()` 才完成（可被取消）
    private var holdDownloads = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func put(_ path: RemotePath, _ text: String, modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        files[path] = File(data: Data(text.utf8), modified: modified)
    }
    func addDirectory(_ path: RemotePath) { directories.insert(path) }
    func addSymlink(_ path: RemotePath, to target: RemotePath) { symlinks[path] = target }
    func addUnavailableName(_ name: String, in directory: RemotePath) { unavailableNames[directory, default: []].append(name) }
    func failStats(_ error: (any Error)?) { statError = error }
    func failDownloads(_ error: (any Error)?) { downloadError = error }
    func failListing(_ path: RemotePath, _ error: any Error) { listError[path] = error }
    func hold() { holdDownloads = true }
    func releaseDownloads() {
        holdDownloads = false
        for c in waiting { c.resume() }
        waiting.removeAll()
    }
    var waitingDownloads: Int { waiting.count }

    func connect(_ profile: HostProfile, verifier: HostKeyVerifier) async throws {}
    func disconnect() async {}
    func realpath(_ path: RemotePath) async throws -> RemotePath { path.isCurrentDirectory ? home : path }

    func listDirectory(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        if let error = listError[path] { throw error }
        let resolved = symlinks[path] ?? path
        guard directories.contains(resolved) || resolved == home else { throw TransportError.noSuchFile(path.displayString) }
        var entries: [RemoteDirectoryEntry] = []
        for child in Set(files.keys).union(directories).union(symlinks.keys) where child.parent == resolved {
            entries.append(.item(try entry(child)))
        }
        for name in unavailableNames[resolved] ?? [] { entries.append(.nameUnavailable(displayName: name)) }
        return entries
    }

    private func entry(_ path: RemotePath) throws -> RemoteItem {
        if symlinks[path] != nil {
            return RemoteItem(path: path, kind: .symlink, size: 10, modified: nil, permissions: 0o120777)
        }
        return try lookup(path)
    }

    func stat(_ path: RemotePath) async throws -> RemoteItem {
        if let statError, path != home { throw statError }
        return try lookup(path)
    }

    private func lookup(_ path: RemotePath) throws -> RemoteItem {
        if let target = symlinks[path] {
            let resolved = try lookup(target)
            return RemoteItem(path: path, kind: resolved.kind, size: resolved.size, modified: resolved.modified,
                              permissions: resolved.permissions)
        }
        if directories.contains(path) || path == home {
            return RemoteItem(path: path, kind: .directory, size: nil, modified: nil, permissions: nil)
        }
        guard let file = files[path] else { throw TransportError.noSuchFile(path.displayString) }
        return RemoteItem(path: path, kind: .file, size: UInt64(file.data.count), modified: file.modified, permissions: 0o100644)
    }

    func read(_ path: RemotePath, offset: UInt64, length: UInt32) async throws -> Data { Data() }
    func download(_ path: RemotePath, to local: URL, progress: @Sendable (UInt64) -> Void) async throws {
        downloadCount += 1
        activeDownloads += 1
        maxActiveDownloads = max(maxActiveDownloads, activeDownloads)
        defer { activeDownloads -= 1 }
        if let downloadError { throw downloadError }
        guard let file = files[symlinks[path] ?? path] else { throw TransportError.noSuchFile(path.displayString) }
        progress(UInt64(file.data.count / 2))
        if holdDownloads {
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append($0) }
            } onCancel: {
                Task { await self.releaseDownloads() }
            }
        }
        if Task.isCancelled {
            cancelledDownloads += 1
            throw CancellationError()
        }
        if let downloadError { throw downloadError }
        try file.data.write(to: local)
        progress(UInt64(file.data.count))
    }
    func upload(_ local: URL, to path: RemotePath, progress: @Sendable (UInt64) -> Void) async throws {
        let data = try Data(contentsOf: local)
        files[path] = File(data: data.prefix(data.count / 2), modified: .now)
        if uploadHeld {
            await withTaskCancellationHandler {
                await withCheckedContinuation { uploadWaiters.append($0) }
            } onCancel: {
                Task { await self.releaseUploads() }
            }
        }
        try Task.checkCancellation()
        files[path] = File(data: data, modified: .now)
        progress(UInt64(data.count))
    }

    func makeDirectory(_ path: RemotePath) async throws {
        guard directories.insert(path).inserted else {
            throw TransportError.operationFailed(path: path.displayString, message: "同名項目")
        }
    }

    func rename(_ from: RemotePath, to: RemotePath) async throws {
        if (failPublishing && from.lastComponent?.display == "incoming") ||
            files[to] != nil || symlinks[to] != nil || directories.contains(to) {
            throw TransportError.operationFailed(path: to.displayString, message: "無法移入目的地")
        }
        let descendants = Set(files.keys).union(directories).union(symlinks.keys)
            .filter { $0.components.starts(with: from.components) }
        guard !descendants.isEmpty else { throw TransportError.noSuchFile(from.displayString) }
        for path in descendants {
            let newPath = to.appending(Array(path.components.dropFirst(from.components.count)))
            if let file = files.removeValue(forKey: path) { files[newPath] = file }
            if let link = symlinks.removeValue(forKey: path) { symlinks[newPath] = link }
            if directories.remove(path) != nil { directories.insert(newPath) }
        }
    }

    func removeFile(_ path: RemotePath) async throws {
        if symlinks.removeValue(forKey: path) != nil { return }
        guard files.removeValue(forKey: path) != nil else { throw TransportError.noSuchFile(path.displayString) }
    }

    func removeDirectory(_ path: RemotePath) async throws {
        let contents = try await listDirectory(path)
        guard contents.isEmpty else { throw TransportError.operationFailed(path: path.displayString, message: "資料夾仍有內容") }
        directories.remove(path)
    }
}

struct StubResolver: HostResolving {
    func resolve(_ alias: String) async throws -> HostProfile {
        HostProfile(alias: alias, hostname: "192.0.2.5", user: "u", port: 22, identityFiles: [], knownHostsFiles: [])
    }
}

/// 已連線的 HostSession＋獨立的快取資料夾
struct PreviewHarness {
    let transport = FileServerTransport()
    let session: HostSession
    let cacheRoot = FileManager.default.temporaryDirectory
        .appending(path: "PreviewLoaderTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    let loader: PreviewLoader

    init() async {
        let trustStore = cacheRoot.appending(path: "known_hosts")
        var config = HostSession.Configuration()
        config.keepaliveInterval = .seconds(3600)
        session = HostSession(alias: "test-host", resolver: StubResolver(),
                              verifier: HostKeyVerifier(appTrustStore: trustStore, homeDirectory: cacheRoot),
                              transport: transport, platformStore: InMemoryPlatformStore(), configuration: config)
        loader = PreviewLoader(cache: PreviewCache(root: cacheRoot.appending(path: "cache")))
        await session.connect()
    }

    func path(_ s: String) -> RemotePath { try! RemotePath(sftpString: s, platform: .posix) }

    func copy(_ s: String) async throws -> URL {
        try await loader.localCopy(of: path(s), alias: "test-host", session: session)
    }
}

func waitUntil(timeout: Duration = .seconds(3), _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

@Suite("PreviewLoader")
struct PreviewLoaderTests {
    @Test func downloadsOnceWhileUnchanged() async throws {
        let h = await PreviewHarness()
        await h.transport.put(h.path("/home/u/README.md"), "# hi")
        let first = try await h.copy("/home/u/README.md")
        let second = try await h.copy("/home/u/README.md")
        #expect(first == second)
        #expect(first.lastPathComponent == "README.md")
        #expect(try String(contentsOf: first, encoding: .utf8) == "# hi")
        #expect(await h.transport.downloadCount == 1)
    }

    @Test func redownloadsAfterRemoteChange() async throws {
        let h = await PreviewHarness()
        let p = h.path("/home/u/a.txt")
        await h.transport.put(p, "v1")
        _ = try await h.copy("/home/u/a.txt")
        // 大小相同、只有 mtime 改變也要重新下載
        await h.transport.put(p, "v2", modified: Date(timeIntervalSince1970: 1_800_000_000))
        let url = try await h.copy("/home/u/a.txt")
        #expect(try String(contentsOf: url, encoding: .utf8) == "v2")
        #expect(await h.transport.downloadCount == 2)
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let h = await PreviewHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        await h.transport.hold()
        async let a = h.copy("/home/u/a.txt")
        async let b = h.copy("/home/u/a.txt")
        #expect(await waitUntil { await h.transport.downloadCount == 1 })
        await h.transport.releaseDownloads()
        let (ua, ub) = try await (a, b)
        #expect(ua == ub)
        #expect(await h.transport.downloadCount == 1)
        #expect(await h.loader.activeDownloads == 0)
    }

    @Test func cancellingOnlyWaiterCancelsDownload() async throws {
        let h = await PreviewHarness()
        let p = h.path("/home/u/big.bin")
        await h.transport.put(p, "payload")
        await h.transport.hold()
        let task = Task { try await h.copy("/home/u/big.bin") }
        #expect(await waitUntil { await h.transport.downloadCount == 1 })
        task.cancel()
        _ = await task.result
        #expect(await waitUntil { await h.transport.cancelledDownloads == 1 })
        #expect(await waitUntil { await h.loader.activeDownloads == 0 })
        #expect(await h.loader.cache.anyCachedFile(for: PreviewCacheKey(alias: "test-host", path: p)) == nil)
    }

    @Test func cancellingOneWaiterKeepsDownloadForOthers() async throws {
        let h = await PreviewHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        await h.transport.hold()
        let prefetch = Task { try await h.copy("/home/u/a.txt") }
        let quickLook = Task { try await h.copy("/home/u/a.txt") }
        #expect(await waitUntil { await h.transport.downloadCount == 1 })
        prefetch.cancel()
        try await Task.sleep(for: .milliseconds(20))
        await h.transport.releaseDownloads()
        let url = try await quickLook.value
        #expect(try String(contentsOf: url, encoding: .utf8) == "data")
        #expect(await h.transport.cancelledDownloads == 0)
    }

    @Test func offlineFallsBackToCachedCopy() async throws {
        let h = await PreviewHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        let cached = try await h.copy("/home/u/a.txt")
        await h.transport.failStats(TransportError.timedOut(operation: "stat"))
        #expect(try await h.copy("/home/u/a.txt") == cached)
        await #expect(throws: TransportError.self) { try await h.copy("/home/u/other.txt") }
    }

    @Test func otherErrorsAreNotMaskedByCache() async throws {
        let h = await PreviewHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        _ = try await h.copy("/home/u/a.txt")
        await h.transport.failStats(TransportError.permissionDenied("/home/u/a.txt"))
        await #expect(throws: TransportError.permissionDenied("/home/u/a.txt")) { try await h.copy("/home/u/a.txt") }
    }

    @Test func directoryIsNotPreviewable() async throws {
        let h = await PreviewHarness()
        await h.transport.addDirectory(h.path("/home/u/link-to-dir"))
        await #expect(throws: PreviewError.notAFile("/home/u/link-to-dir")) { try await h.copy("/home/u/link-to-dir") }
        #expect(await h.transport.downloadCount == 0)
    }
}
