import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

/// 以 `docker pause` 凍結 sshd 模擬網路停滯（封包無回應、TCP 不中斷）。
/// 會暫停共用的測試容器，因此另以 `RUN_DOCKER_PAUSE=1` 開啟，且須單獨執行：
/// `RUN_INTEGRATION=1 RUN_DOCKER_PAUSE=1 swift test --filter NetworkStallTests`
@Suite("網路停滯（docker pause）", .enabled(if: integrationEnabled && ProcessInfo.processInfo.environment["RUN_DOCKER_PAUSE"] == "1"))
struct NetworkStallTests {
    func docker(_ args: String...) async throws {
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/local/bin/docker"), arguments: args, timeout: .seconds(30))
        #expect(out.status == 0, "docker \(args.joined(separator: " "))：\(out.stderrString)")
    }

    @Test func stallTimesOutThenReconnectsAfterResume() async throws {
        let dir = try TempDir()
        var transportConfig = CitadelTransport.Configuration()
        transportConfig.operationTimeout = .seconds(2)
        transportConfig.connectTimeout = .seconds(2)
        let manager = makeManager(dir.url, configure: {
            $0.keepaliveInterval = .milliseconds(500)
            $0.reconnectBaseDelay = .milliseconds(500)
        }, transportConfiguration: transportConfig)
        let session = manager.session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state.isConnected)

        try await docker("pause", "remotefinder-test-sshd")
        let clock = ContinuousClock()
        let start = clock.now
        let stalled = await waitFor(session, timeout: .seconds(15)) { if case .reconnecting = $0 { true } else { false } }
        print("[IT] 停滯後 \(clock.now - start) 進入 \(stalled)")
        #expect(stalled == .reconnecting(attempt: 1))

        // 停滯期間記錄狀態變化，確認重連嘗試會推進而不是卡在握手
        let pauseSeconds = Int(ProcessInfo.processInfo.environment["PAUSE_SECONDS"] ?? "3") ?? 3
        var observed: [SessionState] = []
        let pauseEnd = clock.now + .seconds(pauseSeconds)
        while clock.now < pauseEnd {
            let s = await session.state
            if observed.last != s { observed.append(s); print("[IT] \(clock.now - start) \(s)") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await docker("unpause", "remotefinder-test-sshd")
        let back = await waitFor(session, timeout: .seconds(60)) { $0.isConnected || { if case .failed = $0 { true } else { false } }($0) }
        print("[IT] 恢復後 \(clock.now - start) 狀態 \(back)")
        #expect(back == .connected(home: home))
        await session.disconnect()
    }
}
