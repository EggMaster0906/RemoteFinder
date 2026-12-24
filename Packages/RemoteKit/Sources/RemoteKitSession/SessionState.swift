import Foundation
import RemoteKitCore
import RemoteKitSSH

/// 連線狀態機（§3.4）
///
/// ```
/// disconnected → connecting → connected ⇄ reconnecting → failed
///                     ↓ (host key 未確認)
///               awaitingTrust
/// ```
public enum SessionState: Sendable, Equatable {
    case disconnected
    case connecting
    /// 等待使用者確認指紋；確認後呼叫 `HostSession.trust(_:)`
    case awaitingTrust(HostKeyChallenge)
    /// `home` 為 `realpath(".")` 的結果，其 platform 即偵測到的平台
    case connected(home: RemotePath)
    case reconnecting(attempt: Int)
    case failed(SessionFailure)

    public var isConnected: Bool {
        if case .connected = self { true } else { false }
    }
}

public struct SessionFailure: Sendable, Equatable, Error, LocalizedError {
    public enum Kind: Sendable, Equatable {
        /// 金鑰不符或已撤銷：不提供「仍要連線」
        case hostKeyRejected
        case authentication
        case configuration
        /// 重連次數用完
        case network
    }

    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? { message }
}
