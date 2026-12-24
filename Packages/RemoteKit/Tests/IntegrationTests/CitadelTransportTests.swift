import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH

private struct GatedKeyLookup: ProcessRunner {
    let started: AsyncStream<Void>.Continuation
    let resume: AsyncStream<Void>

    func run(_ executable: URL, arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        started.finish()
        for await _ in resume {}
        return try await SystemProcessRunner().run(executable, arguments: arguments, timeout: timeout)
    }
}

/// 接受 TCP 並保持靜默，讓測試能在 SSH 握手完成前斷線。
private final class SilentPeer: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    let accepted: AsyncStream<any Channel>.Continuation

    init(accepted: AsyncStream<any Channel>.Continuation) { self.accepted = accepted }

    func channelActive(context: ChannelHandlerContext) {
        accepted.yield(context.channel)
        accepted.finish()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
}

@Suite("CitadelTransport × Docker sshd", .enabled(if: integrationEnabled))
struct CitadelTransportTests {
    @Test func realpathDetectsPOSIXHome() async throws {
        let (t, _) = try await DockerFixture.connected()
        let resolved = try await t.realpath(.currentDirectory)
        #expect(resolved == home)
        #expect(resolved.platform == .posix)
        await t.disconnect()
    }

    @Test func disconnectInvalidatesPendingConnectionWithoutClosingReplacement() async throws {
        let dir = try TempDir()
        let profile = try await DockerFixture.profile()
        let (lookups, lookupStarted) = AsyncStream<Void>.makeStream()
        let (resumeLookup, allowLookup) = AsyncStream<Void>.makeStream()
        let slowVerifier = HostKeyVerifier(appTrustStore: dir.url.appending(path: "unused_known_hosts"), homeDirectory: dir.url,
                                          runner: GatedKeyLookup(started: lookupStarted, resume: resumeLookup))
        let transport = CitadelTransport()
        let pending = Task { try await transport.connect(profile, verifier: slowVerifier) }
        defer { allowLookup.finish() }
        for await _ in lookups {}

        await transport.disconnect()
        try await transport.connect(profile, verifier: DockerFixture.verifier(dir.url))
        allowLookup.finish()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(try await transport.realpath(.currentDirectory) == home)
        await transport.disconnect()
        await #expect(throws: TransportError.notConnected) { try await transport.stat(home) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func unfinishedSSHHandshakeClosesSocket(disconnectManually: Bool) async throws {
        let dir = try TempDir()
        let (connections, accepted) = AsyncStream<any Channel>.makeStream()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(SilentPeer(accepted: accepted)) }
            .bind(host: "127.0.0.1", port: 0).get()
        var profile = try await DockerFixture.profile()
        profile.port = try #require(listener.localAddress?.port)
        let endpoint = profile
        let transport = CitadelTransport()
        let pending = Task { try await transport.connect(endpoint, verifier: DockerFixture.verifier(dir.url)) }
        var iterator = connections.makeAsyncIterator()
        let socket = try #require(await iterator.next())

        if disconnectManually {
            await transport.disconnect()
        } else {
            await #expect(throws: TransportError.self) { try await pending.value }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while socket.isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!socket.isActive)
        // 關閉測試端的 channel，讓失敗路徑也能結束。
        if socket.isActive { try? await socket.close() }
        try await listener.close()
        if disconnectManually {
            await #expect(throws: CancellationError.self) { try await pending.value }
        }
    }

    @Test func listsDirectoryAndFlagsNonUTF8Names() async throws {
        let (t, _) = try await DockerFixture.connected()
        let homeEntries = try await t.listDirectory(home)
        let homeItems = homeEntries.compactMap { if case let .item(i) = $0 { i } else { nil } }
        #expect(Set(homeItems.compactMap(\.name?.display)) == ["data", "data-link", "upload"])
        #expect(homeItems.first { $0.name == name("data-link") }?.kind == .symlink)
        #expect(homeItems.first { $0.name == name("data") }?.kind == .directory)

        let entries = try await t.listDirectory(home.appending(name("data")))
        let items = entries.compactMap { if case let .item(i) = $0 { i } else { nil } }
        let unavailable = entries.compactMap { if case let .nameUnavailable(d) = $0 { d } else { nil } }
        #expect(Set(items.compactMap(\.name?.display)) == ["hello.md", "random-1m.bin"])
        // Big5「中文.txt」：Citadel 以 U+FFFD 替換，標記為不可操作（ADR-14）
        #expect(unavailable.count == 1)
        #expect(unavailable.first?.hasSuffix(".txt") == true)
        let hello = try #require(items.first { $0.name == name("hello.md") })
        #expect(hello.kind == .file)
        #expect(hello.size == 36)
        #expect(hello.path == home.appending([name("data"), name("hello.md")]))
        #expect(hello.modified != nil)
        await t.disconnect()
    }

    @Test func statFollowsSymlink() async throws {
        let (t, _) = try await DockerFixture.connected()
        #expect(try await t.stat(home.appending(name("data-link"))).kind == .directory)
        let hello = try await t.stat(home.appending([name("data"), name("hello.md")]))
        #expect(hello.kind == .file && hello.size == 36)
        await t.disconnect()
    }

    @Test func readRange() async throws {
        let (t, _) = try await DockerFixture.connected()
        let data = try await t.read(home.appending([name("data"), name("hello.md")]), offset: 2, length: 6)
        #expect(String(decoding: data, as: UTF8.self) == "測試")
        await t.disconnect()
    }

    @Test func uploadDownloadRoundTripWithProgress() async throws {
        let (t, dir) = try await DockerFixture.connected()
        let work = home.appending([name("upload"), name("rt-\(UUID().uuidString)")])
        try await t.makeDirectory(work)
        // 3 MiB + 123 bytes：不是 chunk 的整數倍
        let payload = Data((0..<(3 * 1024 * 1024 + 123)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let local = dir.url.appendingPathComponent("up.bin")
        try payload.write(to: local)
        let remote = work.appending(name("中文檔名 測試.bin"))

        let upProgress = Mutex<[UInt64]>([])
        try await t.upload(local, to: remote) { n in upProgress.withLock { $0.append(n) } }
        #expect(upProgress.withLock { $0.last } == UInt64(payload.count))
        #expect(try await t.stat(remote).size == UInt64(payload.count))

        let back = dir.url.appendingPathComponent("down.bin")
        let downProgress = Mutex<[UInt64]>([])
        try await t.download(remote, to: back) { n in downProgress.withLock { $0.append(n) } }
        #expect(try Data(contentsOf: back) == payload)
        let steps = downProgress.withLock { $0 }
        #expect(steps.last == UInt64(payload.count))
        #expect(steps == steps.sorted())

        try await t.removeFile(remote)
        try await t.removeDirectory(work)
        await t.disconnect()
    }

    @Test func mkdirRenameRemove() async throws {
        let (t, dir) = try await DockerFixture.connected()
        let work = home.appending([name("upload"), name("ops-\(UUID().uuidString)")])
        try await t.makeDirectory(work)
        let local = dir.url.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: local)
        let a = work.appending(name("a.txt")), b = work.appending(name("b.txt"))
        try await t.upload(local, to: a) { _ in }
        try await t.rename(a, to: b)
        await #expect(throws: TransportError.noSuchFile(a.displayString)) { try await t.stat(a) }
        #expect(try await t.stat(b).size == 5)
        // 非空資料夾不能刪
        await #expect(throws: TransportError.self) { try await t.removeDirectory(work) }
        try await t.removeFile(b)
        try await t.removeDirectory(work)
        await #expect(throws: TransportError.noSuchFile(work.displayString)) { try await t.stat(work) }
        await t.disconnect()
    }

    @Test func permissionDeniedAndMissing() async throws {
        let (t, _) = try await DockerFixture.connected()
        let rootHome = RemotePath.root(.posix).appending(name("root"))
        await #expect(throws: TransportError.permissionDenied(rootHome.displayString)) { try await t.listDirectory(rootHome) }
        let missing = home.appending(name("nope"))
        await #expect(throws: TransportError.noSuchFile(missing.displayString)) { try await t.stat(missing) }
        await t.disconnect()
    }

    @Test func nonUTF8PathIsRejectedBeforeSending() async throws {
        let (t, dir) = try await DockerFixture.connected()
        let big5 = try #require(RemoteName(raw: Data([0xA4, 0xA4, 0xA4, 0xE5]) + Data(".txt".utf8)))
        let path = home.appending([name("data"), big5])
        await #expect(throws: TransportError.pathNotEncodable(path.displayString)) {
            try await t.download(path, to: dir.url.appendingPathComponent("x")) { _ in }
        }
        await t.disconnect()
    }

    @Test func cancelledDownloadRemovesPartialFile() async throws {
        var config = CitadelTransport.Configuration()
        config.chunkSize = 4 * 1024
        config.pipelineWindow = 1
        let (t, dir) = try await DockerFixture.connected(configuration: config)
        let local = dir.url.appendingPathComponent("partial.bin")
        let started = Mutex(false)
        let task = Task {
            try await t.download(home.appending([name("data"), name("random-1m.bin")]), to: local) { _ in
                started.withLock { $0 = true }
            }
        }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: local.path))
        await t.disconnect()
    }

    /// Citadel 的 listDirectory 不關閉目錄 handle；以短生命週期子通道列目錄，連續列 300 次應穩定
    @Test func repeatedListingDoesNotLeak() async throws {
        let (t, _) = try await DockerFixture.connected()
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            for _ in 0..<300 { _ = try await t.listDirectory(home) }
        }
        print("[IT] 300 次列目錄：\(elapsed)")
        #expect(try await t.listDirectory(home).count == 3)
        await t.disconnect()
    }

    @Test func notConnectedThrows() async throws {
        let t = CitadelTransport()
        await #expect(throws: TransportError.notConnected) { try await t.stat(home) }
    }
}

@Suite("Host key × Docker sshd", .enabled(if: integrationEnabled))
struct HostKeyIntegrationTests {
    @Test func unknownThenTrustThenKnown() async throws {
        let dir = try TempDir()
        var profile = try await DockerFixture.profile()
        let empty = dir.url.appendingPathComponent("empty_known_hosts")
        try Data().write(to: empty)
        profile.knownHostsFiles = [empty]
        let verifier = DockerFixture.verifier(dir.url)
        let t = CitadelTransport()

        var challenge: HostKeyChallenge?
        do {
            try await t.connect(profile, verifier: verifier)
            Issue.record("未知 host key 不應連線成功")
        } catch let HostKeyError.unknown(c) {
            challenge = c
        }
        let c = try #require(challenge)
        #expect(c.hostPattern == "[127.0.0.1]:2222")
        #expect(c.key.keyType == "ssh-ed25519")
        #expect(c.otherKnownTypes.isEmpty)

        try verifier.trust(c, knownHostsFiles: profile.knownHostsFiles)
        try await t.connect(profile, verifier: verifier)
        #expect(try await t.realpath(.currentDirectory) == home)
        await t.disconnect()
        #expect(try Data(contentsOf: empty).isEmpty)
    }

    @Test func mismatchIsRejected() async throws {
        let dir = try TempDir()
        var profile = try await DockerFixture.profile()
        // 同類型、不同內容的 key
        let fake = "[127.0.0.1]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGv8yY0b0xK7bqvL3p2y8hX9wQv1oEw3m5n7k3z3c2xA\n"
        let kh = dir.url.appendingPathComponent("kh")
        try Data(fake.utf8).write(to: kh)
        profile.knownHostsFiles = [kh]
        await #expect(throws: HostKeyError.self) {
            try await CitadelTransport().connect(profile, verifier: DockerFixture.verifier(dir.url))
        }
        do {
            try await CitadelTransport().connect(profile, verifier: DockerFixture.verifier(dir.url))
        } catch let HostKeyError.mismatch(alias, key) {
            #expect(alias == DockerFixture.alias)
            #expect(key.keyType == "ssh-ed25519")
        }
    }

    @Test func noUsableKey() async throws {
        let dir = try TempDir()
        var profile = try await DockerFixture.profile()
        let bogus = dir.url.appendingPathComponent("not_a_key")
        try Data("garbage".utf8).write(to: bogus)
        profile.identityFiles = [bogus]
        await #expect(throws: TransportError.noUsablePrivateKey(alias: DockerFixture.alias, triedPaths: [bogus.path])) {
            try await CitadelTransport().connect(profile, verifier: DockerFixture.verifier(dir.url))
        }
    }

    @Test func wrongKeyIsAuthenticationFailure() async throws {
        let dir = try TempDir()
        var profile = try await DockerFixture.profile()
        let other = dir.url.appendingPathComponent("other_ed25519")
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                                                      arguments: ["-q", "-t", "ed25519", "-N", "", "-f", other.path], timeout: .seconds(10))
        #expect(out.status == 0)
        profile.identityFiles = [other]
        await #expect(throws: TransportError.authenticationFailed(alias: DockerFixture.alias)) {
            try await CitadelTransport().connect(profile, verifier: DockerFixture.verifier(dir.url))
        }
    }

    /// 第一把被拒，第二把成功
    @Test func fallsBackToSecondKey() async throws {
        let dir = try TempDir()
        var profile = try await DockerFixture.profile()
        let other = dir.url.appendingPathComponent("other_ed25519")
        _ = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                                                arguments: ["-q", "-t", "ed25519", "-N", "", "-f", other.path], timeout: .seconds(10))
        profile.identityFiles = [other] + profile.identityFiles
        let t = CitadelTransport()
        try await t.connect(profile, verifier: DockerFixture.verifier(dir.url))
        #expect(try await t.realpath(.currentDirectory) == home)
        await t.disconnect()
    }
}
