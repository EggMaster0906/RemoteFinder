import Foundation
import RemoteKitCore
import RemoteKitSSH

/// 解析 alias 的來源；`HostCatalog` 即為實作，測試可注入
public protocol HostResolving: Sendable {
    func resolve(_ alias: String) async throws -> HostProfile
}

extension HostCatalog: HostResolving {}

/// 一台主機的連線：狀態機、平台偵測、keepalive、自動重連（§3.4）
public actor HostSession {
    public struct Configuration: Sendable {
        public var keepaliveInterval: Duration = .seconds(30)
        public var maxReconnectAttempts = 5
        /// 第 n 次重連前等待 base × 2^(n-1)
        public var reconnectBaseDelay: Duration = .seconds(1)
        /// 可注入以便測試
        public var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        public init() {}
    }

    public let alias: String
    public private(set) var state: SessionState = .disconnected {
        didSet {
            guard state != oldValue else { return }
            Self.log.info("\(self.alias, privacy: .public)：\(String(describing: self.state), privacy: .public)")
            for continuation in observers.values { continuation.yield(state) }
        }
    }
    public private(set) var profile: HostProfile?

    private let resolver: any HostResolving
    private let verifier: HostKeyVerifier
    private let transport: any SFTPTransport
    private let platformStore: any PlatformStore
    private let configuration: Configuration
    private var observers: [UUID: AsyncStream<SessionState>.Continuation] = [:]
    /// keepalive 或重連的背景工作；任何時刻最多一個
    private var lifecycle: Task<Void, Never>?
    /// 每次 connect／disconnect 遞增，讓過時的背景工作不會覆寫狀態
    private var generation = 0
    private var isDisconnecting = false

    static let log = RemoteKitLog.logger("HostSession")

    public init(alias: String, resolver: any HostResolving, verifier: HostKeyVerifier,
                transport: any SFTPTransport, platformStore: any PlatformStore,
                configuration: Configuration = Configuration()) {
        self.alias = alias
        self.resolver = resolver
        self.verifier = verifier
        self.transport = transport
        self.platformStore = platformStore
        self.configuration = configuration
    }

    deinit {
        lifecycle?.cancel()
        for observer in observers.values { observer.finish() }
        let transport = transport
        Task { await transport.disconnect() }
    }

    /// 上次偵測到的平台（連線前即可得知，供 UI 使用）
    public var knownPlatform: HostPlatform { platformStore.platform(for: alias) ?? .unknown }

    /// 目前狀態與之後的變化
    public func states() -> AsyncStream<SessionState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SessionState>.makeStream(bufferingPolicy: .bufferingNewest(16))
        continuation.yield(state)
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    // MARK: 生命週期

    public func connect() async {
        guard !isDisconnecting else { return }
        switch state {
        case .connecting, .connected, .reconnecting: return
        default: break
        }
        generation += 1
        lifecycle?.cancel()
        lifecycle = nil
        state = .connecting
        let gen = generation
        do {
            let profile = try await resolver.resolve(alias)
            guard gen == generation else { return }
            self.profile = profile
            let home = try await establish(profile, generation: gen)
            guard gen == generation else { return }
            state = .connected(home: home)
            startKeepalive(gen)
        } catch {
            guard gen == generation else { return }
            state = Self.state(for: error)
        }
    }

    /// 使用者確認指紋後：寫入 App 信任清單並重新連線
    public func trust(_ challenge: HostKeyChallenge) async throws {
        guard case let .awaitingTrust(current) = state, current == challenge else { return }
        try verifier.trust(challenge, knownHostsFiles: profile?.knownHostsFiles ?? [])
        state = .disconnected
        await connect()
    }

    public func disconnect() async {
        generation += 1
        let gen = generation
        isDisconnecting = true
        lifecycle?.cancel()
        lifecycle = nil
        await transport.disconnect()
        guard gen == generation else { return }
        isDisconnecting = false
        state = .disconnected
    }

    /// 連線並取得家目錄（同時偵測平台並持久化）
    private func establish(_ profile: HostProfile, generation gen: Int) async throws -> RemotePath {
        try await transport.connect(profile, verifier: verifier)
        guard gen == generation else { throw CancellationError() }
        let home: RemotePath
        do {
            home = try await transport.realpath(.currentDirectory)
        } catch {
            if gen == generation { await transport.disconnect() }
            throw error
        }
        guard gen == generation else { throw CancellationError() }
        if platformStore.platform(for: alias) != home.platform {
            platformStore.setPlatform(home.platform, for: alias)
        }
        self.profile?.platform = home.platform
        return home
    }

    static func state(for error: any Error) -> SessionState {
        switch error {
        case let HostKeyError.unknown(challenge):
            return .awaitingTrust(challenge)
        case let e as HostKeyError:
            return .failed(SessionFailure(kind: .hostKeyRejected, message: e.localizedDescription))
        case let e as TransportError:
            switch e {
            case .authenticationFailed, .noUsablePrivateKey:
                return .failed(SessionFailure(kind: .authentication, message: e.localizedDescription))
            default:
                return .failed(SessionFailure(kind: .network, message: e.localizedDescription))
            }
        case let e as HostCatalogError:
            return .failed(SessionFailure(kind: .configuration, message: e.localizedDescription))
        default:
            return .failed(SessionFailure(kind: .network, message: error.localizedDescription))
        }
    }

    /// 是否代表連線已失效、需要重連
    static func indicatesLostConnection(_ error: any Error) -> Bool {
        guard let e = error as? TransportError else { return false }
        switch e {
        case .connectionLost, .timedOut, .notConnected: return true
        default: return false
        }
    }

    // MARK: 操作

    /// 在已連線時使用 transport。遇到斷線類錯誤會啟動重連並把錯誤拋回（呼叫端可稍後重試）。
    public func withTransport<T: Sendable>(_ body: @Sendable (any SFTPTransport) async throws -> T) async throws -> T {
        guard state.isConnected, !isDisconnecting else { throw TransportError.notConnected }
        let gen = generation
        do {
            return try await body(transport)
        } catch {
            if gen == generation, Self.indicatesLostConnection(error) { beginReconnect() }
            throw error
        }
    }

    // MARK: keepalive 與重連

    private func startKeepalive(_ gen: Int) {
        let interval = configuration.keepaliveInterval
        let sleep = configuration.sleep
        lifecycle = Task { [weak self] in
            while !Task.isCancelled {
                do { try await sleep(interval) } catch { return }
                guard let self, await self.keepaliveTick(gen) else { return }
            }
        }
    }

    /// 回傳 false 表示停止 keepalive
    private func keepaliveTick(_ gen: Int) async -> Bool {
        guard gen == generation, case let .connected(home) = state else { return false }
        do {
            _ = try await transport.stat(home)
            return true
        } catch {
            guard gen == generation else { return false }
            if Self.indicatesLostConnection(error) {
                Self.log.error("\(self.alias, privacy: .public) keepalive 失敗：\(error.localizedDescription, privacy: .public)")
                beginReconnect()
                return false
            }
            // 其他錯誤（例如家目錄被刪除）不代表斷線
            return true
        }
    }

    private func beginReconnect() {
        guard state.isConnected, let profile else { return }
        generation += 1
        let gen = generation
        lifecycle?.cancel()
        state = .reconnecting(attempt: 1)
        lifecycle = Task { [weak self] in await self?.reconnectLoop(gen, profile: profile) }
    }

    private func reconnectLoop(_ gen: Int, profile: HostProfile) async {
        for attempt in 1...max(1, configuration.maxReconnectAttempts) {
            guard gen == generation, !Task.isCancelled else { return }
            state = .reconnecting(attempt: attempt)
            let delay = configuration.reconnectBaseDelay * (1 << (attempt - 1))
            do { try await configuration.sleep(delay) } catch { return }
            guard gen == generation else { return }
            await transport.disconnect()
            guard gen == generation, !Task.isCancelled else { return }
            do {
                let home = try await establish(profile, generation: gen)
                guard gen == generation else { return }
                state = .connected(home: home)
                startKeepalive(gen)
                return
            } catch {
                guard gen == generation else { return }
                // host key 與認證問題不會因重試而改善
                if error is HostKeyError || !Self.indicatesRetryable(error) {
                    state = Self.state(for: error)
                    return
                }
                Self.log.error("\(self.alias, privacy: .public) 第 \(attempt) 次重連失敗：\(error.localizedDescription, privacy: .public)")
            }
        }
        guard gen == generation else { return }
        state = .failed(SessionFailure(kind: .network,
                                       message: "已重試 \(configuration.maxReconnectAttempts) 次，仍無法重新連線到「\(alias)」"))
    }

    static func indicatesRetryable(_ error: any Error) -> Bool {
        guard let e = error as? TransportError else { return true }
        switch e {
        case .authenticationFailed, .noUsablePrivateKey: return false
        default: return true
        }
    }
}
