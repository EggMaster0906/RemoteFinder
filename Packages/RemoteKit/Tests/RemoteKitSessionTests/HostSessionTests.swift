import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

@Suite("HostSession 狀態機")
struct HostSessionTests {
    @Test func connectDetectsAndPersistsPlatform() async throws {
        let h = Harness()
        #expect(await h.session.state == .disconnected)
        #expect(await h.session.knownPlatform == .unknown)
        await h.session.connect()
        #expect(await h.session.state == .connected(home: posixHome))
        #expect(h.store.platform(for: "test-host") == .posix)
        #expect(await h.session.profile?.platform == .posix)
        await h.session.disconnect()
    }

    @Test func windowsHomeIsDetected() async throws {
        let h = Harness(home: windowsHome)
        await h.session.connect()
        #expect(await h.session.state == .connected(home: windowsHome))
        #expect(await h.session.knownPlatform == .windows)
        await h.session.disconnect()
    }

    @Test func connectEmitsConnectingThenConnected() async throws {
        let h = Harness()
        let collector = Task { await h.states(until: { $0.isConnected }) }
        try await Task.sleep(for: .milliseconds(20))
        await h.session.connect()
        #expect(await collector.value == [.disconnected, .connecting, .connected(home: posixHome)])
        await h.session.disconnect()
    }

    @Test func unknownHostKeyAwaitsTrustThenConnects() async throws {
        let h = Harness()
        let challenge = HostKeyChallenge(alias: "test-host", hostPattern: "192.0.2.5", key: testKey(), otherKnownTypes: ["ssh-rsa"])
        await h.transport.script(connect: [.failure(HostKeyError.unknown(challenge))])
        await h.session.connect()
        #expect(await h.session.state == .awaitingTrust(challenge))

        try await h.session.trust(challenge)
        #expect(await h.session.state == .connected(home: posixHome))
        #expect(await h.transport.connectCount == 2)
        let written = try String(contentsOf: h.trustStore, encoding: .utf8)
        #expect(written == "192.0.2.5 \(testKey().openSSHString)\n")
        await h.session.disconnect()
    }

    @Test func trustIgnoresStaleChallenge() async throws {
        let h = Harness()
        let challenge = HostKeyChallenge(alias: "test-host", hostPattern: "192.0.2.5", key: testKey(), otherKnownTypes: [])
        try await h.session.trust(challenge)
        #expect(await h.session.state == .disconnected)
        #expect(!FileManager.default.fileExists(atPath: h.trustStore.path))
    }

    @Test func mismatchFailsWithoutOverride() async throws {
        let h = Harness()
        await h.transport.script(connect: [.failure(HostKeyError.mismatch(alias: "test-host", key: testKey()))])
        await h.session.connect()
        guard case let .failed(failure) = await h.session.state else { Issue.record("應為 failed"); return }
        #expect(failure.kind == .hostKeyRejected)
        #expect(failure.message.contains("不符"))
    }

    @Test func authenticationFailure() async throws {
        let h = Harness()
        await h.transport.script(connect: [.failure(TransportError.authenticationFailed(alias: "test-host"))])
        await h.session.connect()
        #expect(await h.session.state == .failed(SessionFailure(kind: .authentication,
                                                                message: TransportError.authenticationFailed(alias: "test-host").localizedDescription)))
    }

    @Test func configurationFailure() async throws {
        let error = HostCatalogError.sshConfigFailed(alias: "test-host", status: 255, message: "bad")
        let h = Harness(resolver: StubResolver(result: .failure(error)))
        await h.session.connect()
        #expect(await h.session.state == .failed(SessionFailure(kind: .configuration, message: error.localizedDescription)))
        #expect(await h.transport.connectCount == 0)
    }

    @Test func failureToResolveHomeClosesTransport() async {
        let h = Harness()
        await h.transport.failRealpath(.permissionDenied("."))
        await h.session.connect()
        #expect(await h.session.state == .failed(SessionFailure(kind: .network, message: "沒有權限：.")))
        #expect(await h.transport.connectCount == 1)
        #expect(await h.transport.disconnectCount == 1)
    }

    @Test func errorFromOldConnectionDoesNotRestartNewConnection() async throws {
        let h = Harness(keepalive: .seconds(60))
        await h.session.connect()
        let (started, notifyStarted) = AsyncStream<Void>.makeStream()
        let (resumed, allowError) = AsyncStream<Void>.makeStream()
        let oldRequest = Task {
            try await h.session.withTransport { _ -> Void in
                notifyStarted.finish()
                for await _ in resumed {}
                throw TransportError.connectionLost
            }
        }
        for await _ in started {}
        await h.session.disconnect()
        await h.session.connect()
        allowError.finish()
        await #expect(throws: TransportError.connectionLost) { try await oldRequest.value }
        // 給舊請求可能排入的重連工作時間執行。
        try await Task.sleep(for: .milliseconds(30))
        #expect(await h.session.state == .connected(home: posixHome))
        #expect(await h.transport.connectCount == 2)
        await h.session.disconnect()
    }

    @Test func keepaliveDetectsLossAndReconnects() async throws {
        let h = Harness()
        await h.session.connect()
        let collector = Task { await h.states(until: { $0 == .reconnecting(attempt: 1) }) }
        try await Task.sleep(for: .milliseconds(10))
        await h.transport.failNextStats([TransportError.connectionLost])
        let seen = await collector.value
        #expect(seen.last == .reconnecting(attempt: 1))
        // 重連成功後回到 connected，並繼續 keepalive
        let back = await h.states(until: { $0.isConnected })
        #expect(back.last == .connected(home: posixHome))
        #expect(await h.transport.connectCount == 2)
        #expect(await h.transport.disconnectCount >= 1)
        await h.session.disconnect()
    }

    @Test func keepaliveIgnoresNonConnectionErrors() async throws {
        let h = Harness()
        await h.session.connect()
        await h.transport.failNextStats([TransportError.noSuchFile("/home/u")])
        try await Task.sleep(for: .milliseconds(80))
        #expect(await h.session.state == .connected(home: posixHome))
        #expect(await h.transport.statCount >= 2)
        await h.session.disconnect()
    }

    @Test func reconnectGivesUpAfterFiveAttemptsWithExponentialBackoff() async throws {
        let h = Harness()
        await h.session.connect()
        let lost = TransportError.connectionFailed(host: "192.0.2.5", message: "Network is unreachable")
        await h.transport.script(connect: Array(repeating: .failure(lost), count: 5))
        await h.transport.failNextStats([TransportError.timedOut(operation: "讀取屬性")])
        let seen = await h.states(until: { if case .failed = $0 { true } else { false } })
        guard case let .failed(failure) = seen.last else { Issue.record("應為 failed：\(seen)"); return }
        #expect(failure.kind == .network)
        #expect(seen.contains(.reconnecting(attempt: 5)))
        #expect(await h.transport.connectCount == 6)
        let backoff = h.sleeps.durations.withLock { $0 }.filter { $0 != .milliseconds(5) }
        #expect(backoff == [.milliseconds(1), .milliseconds(2), .milliseconds(4), .milliseconds(8), .milliseconds(16)])
    }

    @Test func reconnectStopsOnHostKeyMismatch() async throws {
        let h = Harness()
        await h.session.connect()
        await h.transport.script(connect: [.failure(HostKeyError.mismatch(alias: "test-host", key: testKey()))])
        await h.transport.failNextStats([TransportError.connectionLost])
        let seen = await h.states(until: { if case .failed = $0 { true } else { false } })
        guard case let .failed(failure) = seen.last else { Issue.record("應為 failed：\(seen)"); return }
        #expect(failure.kind == .hostKeyRejected)
        #expect(await h.transport.connectCount == 2)
    }

    @Test func withTransportRequiresConnection() async throws {
        let h = Harness()
        await #expect(throws: TransportError.notConnected) {
            try await h.session.withTransport { try await $0.stat(posixHome) }
        }
    }

    @Test func withTransportTriggersReconnectOnLostConnection() async throws {
        let h = Harness(keepalive: .seconds(60))
        await h.session.connect()
        await h.transport.failNextStats([TransportError.connectionLost])
        await #expect(throws: TransportError.connectionLost) {
            try await h.session.withTransport { try await $0.stat(posixHome) }
        }
        // 訂閱時會先收到目前狀態（重連工作可能尚未開始），因此以輪詢等待「已重新連線」
        let reconnected = await eventually {
            let count = await h.transport.connectCount
            let connected = await h.session.state.isConnected
            return count == 2 && connected
        }
        #expect(reconnected)
        // 重連後可正常使用
        _ = try await h.session.withTransport { try await $0.stat(posixHome) }
        await h.session.disconnect()
    }

    @Test func disconnectStopsKeepalive() async throws {
        let h = Harness()
        await h.session.connect()
        try await Task.sleep(for: .milliseconds(30))
        await h.session.disconnect()
        #expect(await h.session.state == .disconnected)
        let count = await h.transport.statCount
        try await Task.sleep(for: .milliseconds(50))
        #expect(await h.transport.statCount == count)
    }

    @Test func connectWhileConnectedIsNoop() async throws {
        let h = Harness()
        await h.session.connect()
        await h.session.connect()
        #expect(await h.transport.connectCount == 1)
        await h.session.disconnect()
    }
}

@Suite("PlatformStore 與 SessionManager")
struct PlatformStoreTests {
    @Test func jsonStorePersists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteKitSessionTests-\(UUID().uuidString)/platforms.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        JSONPlatformStore(url: url).setPlatform(.windows, for: "windows-host")
        let reloaded = JSONPlatformStore(url: url)
        #expect(reloaded.platform(for: "windows-host") == .windows)
        #expect(reloaded.platform(for: "other") == nil)
    }

    @Test func managerReusesSessionPerAlias() async throws {
        let catalog = HostCatalog.explicit(configFile: URL(fileURLWithPath: "/nonexistent"))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("x-\(UUID().uuidString)")
        let manager = SessionManager(catalog: catalog, resolver: StubResolver(result: .success(testProfile)),
                                     verifier: HostKeyVerifier(appTrustStore: tmp, homeDirectory: tmp),
                                     platformStore: InMemoryPlatformStore(),
                                     makeTransport: { MockTransport(home: posixHome) })
        let a = manager.session(for: "a")
        let a2 = manager.session(for: "a")
        let b = manager.session(for: "b")
        #expect(a === a2)
        #expect(a !== b)
        #expect(manager.aliases().isEmpty)
    }
}
