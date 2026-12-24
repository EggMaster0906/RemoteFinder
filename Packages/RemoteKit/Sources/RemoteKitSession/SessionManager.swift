import Foundation
import RemoteKitCore
import RemoteKitSSH
import Synchronization

/// 管理所有主機的連線：每台主機一個 `HostSession`
public actor SessionManager {
    public let catalog: HostCatalog
    private let resolver: any HostResolving
    private let verifier: HostKeyVerifier
    private let platformStore: any PlatformStore
    private let makeTransport: @Sendable () -> any SFTPTransport
    private let configuration: HostSession.Configuration
    private let sessions = Mutex<[String: HostSession]>([:])

    public init(catalog: HostCatalog, resolver: (any HostResolving)? = nil, verifier: HostKeyVerifier,
                platformStore: any PlatformStore,
                configuration: HostSession.Configuration = .init(),
                makeTransport: @escaping @Sendable () -> any SFTPTransport = { CitadelTransport() }) {
        self.catalog = catalog
        self.resolver = resolver ?? catalog
        self.verifier = verifier
        self.platformStore = platformStore
        self.configuration = configuration
        self.makeTransport = makeTransport
    }

    /// 使用者的 `~/.ssh/config`、App Support 下的信任清單與平台紀錄
    public static func standard() -> SessionManager {
        SessionManager(catalog: .user(), verifier: .standard(), platformStore: JSONPlatformStore.standard())
    }

    /// 側邊欄的主機清單（設定檔變更後重新呼叫即可重新載入）
    public nonisolated func aliases() -> [String] { catalog.aliases() }

    /// 同一 alias 一律回傳同一個 `HostSession`（UI 可同步取得）
    public nonisolated func session(for alias: String) -> HostSession {
        sessions.withLock { sessions in
            if let existing = sessions[alias] { return existing }
            let session = HostSession(alias: alias, resolver: resolver, verifier: verifier, transport: makeTransport(),
                                      platformStore: platformStore, configuration: configuration)
            sessions[alias] = session
            return session
        }
    }

    /// 上次偵測到的平台（尚未連線時供側邊欄圖示使用）
    public nonisolated func knownPlatform(for alias: String) -> HostPlatform {
        platformStore.platform(for: alias) ?? .unknown
    }

    public func disconnectAll() async {
        for session in sessions.withLock({ Array($0.values) }) { await session.disconnect() }
    }
}
