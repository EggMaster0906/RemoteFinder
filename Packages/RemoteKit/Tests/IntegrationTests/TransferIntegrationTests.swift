import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession
@testable import RemoteKitTransfer

/// 以真實 SFTP 驗證 Phase 4 的下載佇列（F9、F10）
@Suite("TransferEngine × Docker sshd", .enabled(if: integrationEnabled), .serialized)
struct TransferIntegrationTests {
    func connectedSession(_ dir: TempDir, manager: SessionManager? = nil) async throws -> HostSession {
        let session = (manager ?? makeManager(dir.url)).session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state.isConnected)
        return session
    }

    func files(under root: URL) -> [String] {
        let base = root.standardizedFileURL.path + "/"
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (e?.compactMap { ($0 as? URL)?.standardizedFileURL.path.replacingOccurrences(of: base, with: "") } ?? []).sorted()
    }

    @Test func downloadsFolderWithNonUTF8NameSkipped() async throws {
        let dir = try TempDir()
        let session = try await connectedSession(dir)
        let engine = TransferEngine()
        let destination = dir.url.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        // data-link 是指向 data 的 symlink：當成資料夾下載
        let link = try await session.withTransport { try await $0.stat(home.appending(name("data-link"))) }
        let symlinkItem = RemoteItem(path: link.path, kind: .symlink, size: nil, modified: nil, permissions: nil)
        let id = await engine.download(symlinkItem, alias: DockerFixture.alias, session: session,
                                       to: destination.appending(path: "data-link"))
        let record = try #require(await engine.waitUntilFinished(id))
        #expect(record.state == .completed)
        #expect(record.isDirectory)
        #expect(record.totalFiles == 2)
        #expect(record.skipped.count == 1)
        #expect(record.skipped.first?.hasSuffix("（檔名不是 UTF-8）") == true)
        #expect(files(under: destination) == ["data-link", "data-link/hello.md", "data-link/random-1m.bin"])
        let local = try Data(contentsOf: destination.appending(path: "data-link/random-1m.bin"))
        let reference = dir.url.appending(path: "reference.bin")
        try await session.withTransport {
            try await $0.download(home.appending([name("data"), name("random-1m.bin")]), to: reference, progress: { _ in })
        }
        #expect(local.count == 1_048_576)
        #expect(local == (try Data(contentsOf: reference)))
        #expect(record.transferredBytes == record.totalBytes)
        await session.disconnect()
    }

    @Test func downloadsEdgeCasesAndKeepsBothLongNames() async throws {
        let dir = try TempDir()
        let session = try await connectedSession(dir)
        let engine = TransferEngine()
        let (folder, longFile) = try await session.withTransport {
            let folder = try await $0.stat(edgeCases)
            let longFile = try await $0.stat(edgeCases.appending(name(maximumLengthName)))
            return (folder, longFile)
        }
        let destination = dir.url.appending(path: "out", directoryHint: .isDirectory)
        let id = await engine.download(folder, alias: DockerFixture.alias, session: session, to: destination)
        let record = try #require(await engine.waitUntilFinished(id))
        #expect(record.state == .completed)
        #expect(record.skipped.filter { $0 == "bad-�.txt（檔名不是 UTF-8）" }.count == 3)
        #expect(record.skipped.contains("broken-link（無法讀取連結目標）"))
        #expect(record.skipped.contains("loop-link（無法讀取連結目標）"))
        #expect(record.skipped.contains("dir-link（指向資料夾的連結）"))
        #expect(record.skipped.contains("denied（無法讀取）"))
        #expect(files(under: destination) == [maximumLengthName, "body.txt", "denied", "empty", "file-link"])
        #expect(try Data(contentsOf: destination.appending(path: "file-link")) == Data("linked content\n".utf8))

        let original = destination.appending(path: maximumLengthName)
        let copyID = await engine.download(longFile, alias: DockerFixture.alias, session: session, to: original)
        let copy = try #require(await engine.waitUntilFinished(copyID))
        #expect(copy.state == .completed)
        #expect(copy.destination.lastPathComponent == String(repeating: "0", count: 249) + " 2.txt")
        #expect(try Data(contentsOf: original) == Data("long name\n".utf8))
        #expect(try Data(contentsOf: copy.destination) == Data("long name\n".utf8))
        await session.disconnect()
    }

    @Test func largeFileDownloadsAtomicallyWithProgress() async throws {
        let dir = try TempDir()
        let session = try await connectedSession(dir)
        // 上傳 8 MB 測試檔到 upload/
        let work = home.appending([name("upload"), name("transfer-\(UUID().uuidString)")])
        let remote = work.appending(name("big.bin"))
        let source = dir.url.appending(path: "source.bin")
        let payload = patterned(8 * 1024 * 1024, multiplier: 31)
        try payload.write(to: source)
        try await session.withTransport { try await $0.makeDirectory(work) }
        try await session.withTransport { try await $0.upload(source, to: remote, progress: { _ in }) }

        var config = TransferEngine.Configuration()
        config.progressInterval = .milliseconds(20)
        let engine = TransferEngine(configuration: config)
        let item = try await session.withTransport { try await $0.stat(remote) }
        let target = dir.url.appending(path: "big.bin")
        let stream = await engine.updates()
        let id = await engine.download(item, alias: DockerFixture.alias, session: session, to: target)
        var sawPartial = false
        for await records in stream {
            guard let r = records.first(where: { $0.id == id }) else { continue }
            if r.state == .running, r.transferredBytes > 0, r.transferredBytes < payload.count {
                sawPartial = true
                // 下載中目的地還沒有檔案（先寫入暫存位置）
                #expect(!FileManager.default.fileExists(atPath: target.path))
            }
            if r.state.isFinished { break }
        }
        let record = try #require(await engine.record(id))
        #expect(record.state == .completed)
        #expect(try Data(contentsOf: target) == payload)
        print("[IT] 8 MB 下載中觀察到部分進度：\(sawPartial)")

        try await session.withTransport { try await $0.removeFile(remote) }
        try await session.withTransport { try await $0.removeDirectory(work) }
        await session.disconnect()
    }
}

/// 傳輸中網路停滯：標記失敗、App 不卡死，恢復後可重試（F12）。
/// 會暫停共用的測試容器：`RUN_INTEGRATION=1 RUN_DOCKER_PAUSE=1 swift test --filter TransferStallTests`
@Suite("傳輸中網路停滯（docker pause）",
       .enabled(if: integrationEnabled && ProcessInfo.processInfo.environment["RUN_DOCKER_PAUSE"] == "1"))
struct TransferStallTests {
    func docker(_ args: String...) async throws {
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/local/bin/docker"), arguments: args, timeout: .seconds(30))
        #expect(out.status == 0, "docker \(args.joined(separator: " "))：\(out.stderrString)")
    }

    @Test func stallFailsTransferThenRetrySucceeds() async throws {
        let dir = try TempDir()
        var transportConfig = CitadelTransport.Configuration()
        transportConfig.operationTimeout = .seconds(2)
        transportConfig.connectTimeout = .seconds(2)
        let manager = makeManager(dir.url, configure: {
            $0.keepaliveInterval = .milliseconds(500)
            $0.reconnectBaseDelay = .milliseconds(500)
            $0.maxReconnectAttempts = 10
        }, transportConfiguration: transportConfig)
        let session = manager.session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state.isConnected)

        // 256 MB：本機 Docker 上也需要幾秒，足以在下載途中暫停
        let work = home.appending([name("upload"), name("stall-\(UUID().uuidString)")])
        let remote = work.appending(name("big.bin"))
        let source = dir.url.appending(path: "source.bin")
        let payload = patterned(256 * 1024 * 1024, multiplier: 7)
        try payload.write(to: source)
        try await session.withTransport { try await $0.makeDirectory(work) }
        try await session.withTransport { try await $0.upload(source, to: remote, progress: { _ in }) }
        let item = try await session.withTransport { try await $0.stat(remote) }

        var engineConfig = TransferEngine.Configuration()
        engineConfig.progressInterval = .milliseconds(5)
        let engine = TransferEngine(configuration: engineConfig)
        let target = dir.url.appending(path: "big.bin")
        let id = await engine.download(item, alias: DockerFixture.alias, session: session, to: target)
        // 開始傳輸後暫停容器
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while clock.now < deadline, (await engine.record(id)?.transferredBytes ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await docker("pause", "remotefinder-test-sshd")
        let pausedAt = clock.now
        print("[IT] 暫停時已下載 \(await engine.record(id)?.transferredBytes ?? 0) bytes")
        let failed = await engine.waitUntilFinished(id)
        print("[IT] 暫停後 \(clock.now - pausedAt) 傳輸結束：\(String(describing: failed?.state))")
        #expect(failed?.state == .failed("與「\(DockerFixture.alias)」的連線中斷，恢復連線後可重試"))
        #expect(!FileManager.default.fileExists(atPath: target.path))

        try await docker("unpause", "remotefinder-test-sshd")
        // 不等重連完成就按「重試」：傳輸會等主機重新連上再開始
        print("[IT] 恢復後立即重試，此時狀態：\(await session.state)")
        await engine.retry(id)
        let retried = await engine.waitUntilFinished(id)
        #expect(retried?.state == .completed)
        #expect(retried?.attempt == 2)
        #expect(try Data(contentsOf: target) == payload)

        try await session.withTransport { try await $0.removeFile(remote) }
        try await session.withTransport { try await $0.removeDirectory(work) }
        await session.disconnect()
    }
}

/// 內容不重複的測試資料（debug build 下也夠快）
func patterned(_ count: Int, multiplier: Int) -> Data {
    var data = Data(count: count)
    data.withUnsafeMutableBytes { buffer in
        for i in 0..<count { buffer[i] = UInt8(truncatingIfNeeded: (i &* multiplier) ^ (i >> 13)) }
    }
    return data
}
