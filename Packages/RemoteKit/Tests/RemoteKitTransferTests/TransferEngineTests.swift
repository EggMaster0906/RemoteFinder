import Foundation
import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession
import Testing
@testable import RemoteKitTransfer

/// 已連線的 HostSession＋獨立的本機目的地資料夾
struct TransferHarness {
    let transport = FileServerTransport()
    let session: HostSession
    let engine: TransferEngine
    let downloads = FileManager.default.temporaryDirectory
        .appending(path: "TransferEngineTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    init(scheduler: TransferScheduler = TransferScheduler()) async {
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        var config = HostSession.Configuration()
        config.keepaliveInterval = .seconds(3600)
        config.maxReconnectAttempts = 1
        config.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        session = HostSession(alias: "test-host", resolver: StubResolver(),
                              verifier: HostKeyVerifier(appTrustStore: downloads.appending(path: ".known_hosts"),
                                                        homeDirectory: downloads),
                              transport: transport, platformStore: InMemoryPlatformStore(), configuration: config)
        var engineConfig = TransferEngine.Configuration()
        engineConfig.progressInterval = .milliseconds(10)
        engine = TransferEngine(scheduler: scheduler, configuration: engineConfig)
        await session.connect()
    }

    func path(_ s: String) -> RemotePath { try! RemotePath(sftpString: s, platform: .posix) }

    func item(_ s: String) async throws -> RemoteItem {
        try await session.withTransport { [p = path(s)] in try await $0.stat(p) }
    }

    func download(_ s: String, as name: String? = nil) async throws -> TransferID {
        let item = try await item(s)
        let local = downloads.appending(path: name ?? item.name!.display)
        return await engine.download(item, alias: "test-host", session: session, to: local)
    }

    func finished(_ id: TransferID) async -> TransferRecord {
        await engine.waitUntilFinished(id)!
    }

    /// 目的地資料夾內的檔案（相對路徑），不含隱藏的信任清單
    func localTree() -> [String] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: downloads, includingPropertiesForKeys: nil) else { return [] }
        let base = downloads.standardizedFileURL.path + "/"
        return e.compactMap { ($0 as? URL)?.standardizedFileURL.path.replacingOccurrences(of: base, with: "") }
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    func text(_ relative: String) -> String? {
        try? String(contentsOf: downloads.appending(path: relative), encoding: .utf8)
    }
}

@Suite("TransferEngine")
struct TransferEngineTests {
    @Test func downloadsFileToDestination() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/report.md"), "# report")
        let id = try await h.download("/home/u/report.md")
        let record = await h.finished(id)
        #expect(record.state == .completed)
        #expect(record.transferredBytes == 8)
        #expect(record.totalBytes == 8)
        #expect(record.completedFiles == 1)
        #expect(record.fractionCompleted == 1)
        #expect(record.destination.lastPathComponent == "report.md")
        #expect(h.text("report.md") == "# report")
        #expect(h.localTree() == ["report.md"])
    }

    @Test func neverOverwritesExistingFile() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "remote")
        try "local".write(to: h.downloads.appending(path: "a.txt"), atomically: true, encoding: .utf8)
        let record = await h.finished(try await h.download("/home/u/a.txt"))
        #expect(record.state == .completed)
        #expect(record.destination.lastPathComponent == "a 2.txt")
        #expect(h.text("a.txt") == "local")
        #expect(h.text("a 2.txt") == "remote")
    }

    @Test func uniqueNames() {
        let dir = URL(filePath: "/tmp/x/")
        #expect(TransferEngine.uniqueName(dir.appending(path: "a.txt"), 2).lastPathComponent == "a 2.txt")
        #expect(TransferEngine.uniqueName(dir.appending(path: "folder"), 3).lastPathComponent == "folder 3")
        #expect(TransferEngine.uniqueName(dir.appending(path: ".bashrc"), 2).lastPathComponent == ".bashrc 2")
        #expect(TransferEngine.uniqueName(dir.appending(path: "a.tar.gz"), 2).lastPathComponent == "a 2.tar.gz")
        #expect(TransferEngine.uniqueName(dir.appending(path: "v1.2.zip"), 2).lastPathComponent == "v1.2 2.zip")
    }

    @Test func longUniqueNamesKeepWholeCharactersAndExtensions() {
        let dir = URL(filePath: "/tmp/x/")
        let stem = String(repeating: "😀", count: 125)
        let local = dir.appending(path: stem + "a.txt")
        let copy = TransferEngine.uniqueName(local, 2)
        #expect(copy.lastPathComponent == String(stem.dropLast()) + " 2.txt")
        #expect(copy.lastPathComponent.utf16.count <= 255)

        let posixStem = String(repeating: "界", count: 82)
        let numbered = TransferEngine.numberedName(posixStem + "ab.tar.gz", extension: "gz", number: 2) { $0.utf8.count }
        #expect(numbered == posixStem + " 2.tar.gz")
        #expect(numbered.utf8.count == 255)
    }

    @Test func downloadsFolderRecursively() async throws {
        let h = await TransferHarness()
        let t = h.transport
        await t.addDirectory(h.path("/home/u/proj"))
        await t.addDirectory(h.path("/home/u/proj/src"))
        await t.addDirectory(h.path("/home/u/proj/src/deep"))
        await t.addDirectory(h.path("/home/u/proj/empty"))
        await t.put(h.path("/home/u/proj/README.md"), "readme")
        await t.put(h.path("/home/u/proj/src/main.swift"), "print(1)")
        await t.put(h.path("/home/u/proj/src/deep/x.txt"), "x")
        await t.put(h.path("/home/u/other.txt"), "linked")
        await t.addSymlink(h.path("/home/u/proj/link.txt"), to: h.path("/home/u/other.txt"))
        await t.addSymlink(h.path("/home/u/proj/loop"), to: h.path("/home/u/proj"))
        await t.addSymlink(h.path("/home/u/proj/broken"), to: h.path("/home/u/missing"))
        await t.addUnavailableName("big5-\u{FFFD}.txt", in: h.path("/home/u/proj/src"))

        let record = await h.finished(try await h.download("/home/u/proj"))
        #expect(record.state == .completed)
        #expect(record.isDirectory)
        #expect(record.totalFiles == 4)
        #expect(record.completedFiles == 4)
        #expect(record.totalBytes == 6 + 8 + 1 + 6)
        #expect(record.transferredBytes == record.totalBytes)
        #expect(h.localTree() == ["proj", "proj/README.md", "proj/empty", "proj/link.txt", "proj/src",
                                  "proj/src/deep", "proj/src/deep/x.txt", "proj/src/main.swift"])
        #expect(h.text("proj/link.txt") == "linked")
        #expect(record.skipped.sorted() == ["broken（無法讀取連結目標）", "loop（指向資料夾的連結）",
                                            "src/big5-\u{FFFD}.txt（檔名不是 UTF-8）"])
    }

    @Test func folderSkipsNamesThatCollideOnMac() async throws {
        let h = await TransferHarness()
        await h.transport.addDirectory(h.path("/home/u/d"))
        await h.transport.put(h.path("/home/u/d/Readme.md"), "upper")
        await h.transport.put(h.path("/home/u/d/readme.md"), "lower")
        let record = await h.finished(try await h.download("/home/u/d"))
        #expect(record.state == .completed)
        #expect(record.totalFiles == 1)
        #expect(record.skipped == ["readme.md（與同資料夾的其他項目在 Mac 上同名）"])
        #expect(h.text("d/Readme.md") == "upper")
    }

    @Test func unreadableSubfolderIsSkipped() async throws {
        let h = await TransferHarness()
        await h.transport.addDirectory(h.path("/home/u/d"))
        await h.transport.addDirectory(h.path("/home/u/d/secret"))
        await h.transport.put(h.path("/home/u/d/ok.txt"), "ok")
        await h.transport.failListing(h.path("/home/u/d/secret"), TransportError.permissionDenied("/home/u/d/secret"))
        let record = await h.finished(try await h.download("/home/u/d"))
        #expect(record.state == .completed)
        #expect(record.skipped == ["secret（無法讀取）"])
        #expect(h.localTree() == ["d", "d/ok.txt", "d/secret"])
    }

    @Test func cancelRemovesPartialFiles() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/big.bin"), String(repeating: "x", count: 1000))
        await h.transport.hold()
        let id = try await h.download("/home/u/big.bin")
        #expect(await waitUntil { await h.transport.waitingDownloads == 1 })
        // 進行中可看到部分進度
        #expect(await waitUntil { await h.engine.record(id)?.transferredBytes == 500 })
        #expect(await h.engine.record(id)?.state == .running)
        await h.engine.cancel(id)
        let record = await h.finished(id)
        #expect(record.state == .cancelled)
        #expect(h.localTree().isEmpty)
    }

    @Test func connectionLossFailsAndRetrySucceeds() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        let item = try await h.item("/home/u/a.txt")
        await h.transport.failDownloads(TransportError.connectionLost)
        let id = await h.engine.download(item, alias: "test-host", session: h.session,
                                         to: h.downloads.appending(path: "a.txt"))
        let failed = await h.finished(id)
        #expect(failed.state == .failed("與「test-host」的連線中斷，恢復連線後可重試"))
        #expect(failed.state.isRetryable)
        #expect(h.localTree().isEmpty)

        // 連線恢復後手動重試（F12）
        await h.transport.failDownloads(nil)
        await h.session.disconnect()
        await h.session.connect()
        await h.engine.retry(id)
        let retried = await h.finished(id)
        #expect(retried.state == .completed)
        #expect(retried.attempt == 2)
        #expect(h.text("a.txt") == "data")
    }

    @Test func retryReconnectsDisconnectedHost() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        let item = try await h.item("/home/u/a.txt")
        await h.session.disconnect()
        let id = await h.engine.download(item, alias: "test-host", session: h.session,
                                         to: h.downloads.appending(path: "a.txt"))
        #expect(await h.finished(id).state.isRetryable)
        // 使用者按「重試」：自動連線後下載
        await h.engine.retry(id)
        #expect(await h.finished(id).state == .completed)
        #expect(await h.session.state.isConnected)
        #expect(h.text("a.txt") == "data")
    }

    @Test func notConnectedFailsImmediately() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        let item = try await h.item("/home/u/a.txt")
        await h.session.disconnect()
        let id = await h.engine.download(item, alias: "test-host", session: h.session,
                                         to: h.downloads.appending(path: "a.txt"))
        #expect(await h.finished(id).state == .failed("與「test-host」的連線中斷，恢復連線後可重試"))
    }

    @Test func folderFailsAsAWholeWhenConnectionDrops() async throws {
        let h = await TransferHarness()
        await h.transport.addDirectory(h.path("/home/u/d"))
        await h.transport.put(h.path("/home/u/d/a.txt"), "a")
        await h.transport.put(h.path("/home/u/d/b.txt"), "b")
        await h.transport.failDownloads(TransportError.connectionLost)
        let record = await h.finished(try await h.download("/home/u/d"))
        #expect(record.state == .failed("與「test-host」的連線中斷，恢復連線後可重試"))
        #expect(h.localTree().isEmpty)
    }

    @Test func respectsConcurrencyLimitAndQueues() async throws {
        let h = await TransferHarness(scheduler: TransferScheduler(limit: 2, quickLookReserve: 0))
        for i in 0..<5 { await h.transport.put(h.path("/home/u/f\(i).txt"), "\(i)") }
        await h.transport.hold()
        var ids: [TransferID] = []
        for i in 0..<5 { ids.append(try await h.download("/home/u/f\(i).txt")) }
        #expect(await waitUntil { await h.transport.waitingDownloads == 2 })
        let states = await h.engine.records.map(\.state)
        #expect(states.filter { $0 == .running }.count == 2)
        #expect(states.filter { $0 == .queued }.count == 3)
        await h.transport.releaseDownloads()
        for id in ids { #expect(await h.finished(id).state == .completed) }
        #expect(await h.transport.maxActiveDownloads == 2)
    }

    @Test func cancelAllAndClearFinished() async throws {
        let h = await TransferHarness(scheduler: TransferScheduler(limit: 1, quickLookReserve: 0))
        for i in 0..<3 { await h.transport.put(h.path("/home/u/f\(i).txt"), "\(i)") }
        await h.transport.hold()
        var ids: [TransferID] = []
        for i in 0..<3 { ids.append(try await h.download("/home/u/f\(i).txt")) }
        #expect(await waitUntil { await h.transport.waitingDownloads == 1 })
        await h.engine.cancelAll()
        for id in ids { #expect(await h.finished(id).state == .cancelled) }
        #expect(h.localTree().isEmpty)
        await h.engine.clearFinished()
        #expect(await h.engine.records.isEmpty)
    }

    @Test func updatesStreamPublishesChanges() async throws {
        let h = await TransferHarness()
        await h.transport.put(h.path("/home/u/a.txt"), "data")
        let stream = await h.engine.updates()
        let id = try await h.download("/home/u/a.txt")
        var sawCompleted = false
        for await records in stream {
            if records.first(where: { $0.id == id })?.state == .completed {
                sawCompleted = true
                break
            }
        }
        #expect(sawCompleted)
    }

    @Test func speedMeter() {
        var m = SpeedMeter(window: 5)
        #expect(m.record(time: 0, bytes: 0) == nil)
        #expect(m.record(time: 0.2, bytes: 100) == nil)
        #expect(m.record(time: 1, bytes: 1000) == 1000)
        #expect(m.record(time: 2, bytes: 3000) == 1500)
        // 舊取樣超過時間窗後被捨棄
        _ = m.record(time: 7, bytes: 8000)
        #expect(m.record(time: 8, bytes: 9000) == 1000)
        // 重試後 bytes 歸零：重新取樣
        #expect(m.record(time: 9, bytes: 0) == nil)
    }

    @Test func previewWaitsBehindUserTransfersButKeepsPriority() async throws {
        // 名額 1、無保留：預取排在使用者操作之後；被 Quick Look 要求後提升
        let scheduler = TransferScheduler(limit: 1, quickLookReserve: 0)
        let h = await TransferHarness(scheduler: scheduler)
        let loader = PreviewLoader(cache: PreviewCache(root: h.downloads.appending(path: ".cache")), scheduler: scheduler)
        await h.transport.put(h.path("/home/u/a.md"), "# a")
        let gate = Gate(), recorder = Recorder()
        let holder = Task { try await scheduler.withSlot(priority: .user) { await gate.wait() } }
        #expect(await waitUntil { await scheduler.runningCount == 1 })
        let other = Task {
            try await scheduler.withSlot(priority: .prefetch) {
                await recorder.note("other-prefetch, downloads so far: \(await h.transport.downloadCount)")
            }
        }
        #expect(await waitUntil { await scheduler.waitingCount == 1 })
        let session = h.session, path = h.path("/home/u/a.md")
        let prefetch = Task { try await loader.localCopy(of: path, alias: "test-host", session: session, priority: .prefetch) }
        #expect(await waitUntil { await scheduler.waitingCount == 2 })
        let quickLook = Task { try await loader.localCopy(of: path, alias: "test-host", session: session, priority: .quickLook) }
        #expect(await waitUntil { await loader.activeDownloads == 1 })
        try await Task.sleep(for: .milliseconds(20))
        await gate.release()
        let url = try await quickLook.value
        _ = try await prefetch.value
        try await other.value
        try await holder.value
        #expect(try String(contentsOf: url, encoding: .utf8) == "# a")
        #expect(await h.transport.downloadCount == 1)
        #expect(await recorder.events == ["other-prefetch, downloads so far: 1"])
    }
}

@Suite("TransferListModel")
@MainActor
struct TransferListModelTests {
    @Test func mirrorsEngineAndCountsAdditions() async throws {
        let h = await TransferHarness(scheduler: TransferScheduler(limit: 1, quickLookReserve: 0))
        let model = TransferListModel(engine: h.engine)
        model.start()
        await h.transport.put(h.path("/home/u/a.txt"), String(repeating: "a", count: 100))
        await h.transport.put(h.path("/home/u/b.txt"), String(repeating: "b", count: 300))
        await h.transport.hold()
        let a = try await h.download("/home/u/a.txt")
        let b = try await h.download("/home/u/b.txt")
        #expect(await waitUntil { @MainActor in model.records.count == 2 })
        #expect(model.additions >= 1)
        #expect(model.remainingCount == 2)
        // a 進行中（已下載一半）、b 排隊：(50 + 0) / (100 + 300)
        #expect(await waitUntil { @MainActor in model.overallFraction == 50.0 / 400.0 })

        model.cancel(b)
        #expect(await h.finished(b).state == .cancelled)
        await h.transport.releaseDownloads()
        #expect(await h.finished(a).state == .completed)
        #expect(await waitUntil { @MainActor in model.remainingCount == 0 && model.hasFinished })
        #expect(model.overallFraction == nil)

        model.retry(b)
        #expect(await waitUntil { @MainActor in model.records.first { $0.id == b }?.state == .completed })
        let before = model.additions
        model.clearFinished()
        #expect(await waitUntil { @MainActor in model.records.isEmpty })
        #expect(model.additions == before)
    }
}
