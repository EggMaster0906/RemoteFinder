import Foundation
import Synchronization
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

/// 保留最後建立的 transport，用來從外部模擬斷線
final class TransportSpy: Sendable {
    let last = Mutex<CitadelTransport?>(nil)
}

func makeManager(_ dir: URL, knownHostsOverride: URL? = nil, spy: TransportSpy = TransportSpy(),
                 configure: (inout HostSession.Configuration) -> Void = { _ in },
                 transportConfiguration: CitadelTransport.Configuration = .init()) -> SessionManager {
    var config = HostSession.Configuration()
    config.keepaliveInterval = .milliseconds(200)
    config.reconnectBaseDelay = .milliseconds(100)
    configure(&config)
    let catalog = DockerFixture.catalog()
    let resolver = OverridingResolver(catalog: catalog, knownHosts: knownHostsOverride)
    return SessionManager(catalog: catalog, resolver: resolver, verifier: DockerFixture.verifier(dir),
                          platformStore: JSONPlatformStore(url: dir.appendingPathComponent("platforms.json")),
                          configuration: config) {
        let t = CitadelTransport(configuration: transportConfiguration)
        spy.last.withLock { $0 = t }
        return t
    }
}

struct OverridingResolver: HostResolving {
    let catalog: HostCatalog
    let knownHosts: URL?
    func resolve(_ alias: String) async throws -> HostProfile {
        var p = try await catalog.resolve(alias)
        if let knownHosts { p.knownHostsFiles = [knownHosts] }
        return p
    }
}

func waitFor(_ session: HostSession, timeout: Duration = .seconds(10),
             _ predicate: @Sendable (SessionState) -> Bool) async -> SessionState {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        let s = await session.state
        if predicate(s) { return s }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await session.state
}

@Suite("SessionManager × Docker sshd", .enabled(if: integrationEnabled))
struct SessionIntegrationTests {
    @Test func connectBrowseAndPersistPlatform() async throws {
        let dir = try TempDir()
        let manager = makeManager(dir.url)
        #expect(manager.aliases() == [DockerFixture.alias])
        let session = manager.session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state == .connected(home: home))
        let entries = try await session.withTransport { try await $0.listDirectory(home) }
        #expect(entries.count == 3)
        #expect(JSONPlatformStore(url: dir.url.appendingPathComponent("platforms.json")).platform(for: DockerFixture.alias) == .posix)
        await manager.disconnectAll()
        #expect(await session.state == .disconnected)
    }

    @Test func trustFlowThroughSession() async throws {
        let dir = try TempDir()
        let empty = dir.url.appendingPathComponent("empty_known_hosts")
        try Data().write(to: empty)
        let manager = makeManager(dir.url, knownHostsOverride: empty)
        let session = manager.session(for: DockerFixture.alias)
        await session.connect()
        guard case let .awaitingTrust(challenge) = await session.state else {
            Issue.record("應為 awaitingTrust：\(await session.state)")
            return
        }
        #expect(challenge.key.fingerprintSHA256.hasPrefix("SHA256:"))
        try await session.trust(challenge)
        #expect(await session.state == .connected(home: home))
        #expect(try Data(contentsOf: empty).isEmpty)
        await session.disconnect()
    }

    /// 從外部關閉 transport（模擬連線中斷）→ keepalive 偵測 → 自動重連 → 可繼續使用
    @Test func reconnectsAfterConnectionDrop() async throws {
        let dir = try TempDir()
        let spy = TransportSpy()
        let manager = makeManager(dir.url, spy: spy)
        let session = manager.session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state.isConnected)
        let transport = try #require(spy.last.withLock { $0 })
        await transport.disconnect()

        let recovering = await waitFor(session) { if case .reconnecting = $0 { true } else { false } }
        #expect(recovering == .reconnecting(attempt: 1))
        let back = await waitFor(session) { $0.isConnected }
        #expect(back == .connected(home: home))
        let item = try await session.withTransport { try await $0.stat(home.appending(name("data"))) }
        #expect(item.kind == .directory)
        await session.disconnect()
    }
}
