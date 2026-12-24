import Crypto
import Foundation
import NIOCore
import NIOSSH
import Synchronization

/// known_hosts 中查到的一筆紀錄（只取類型與 base64 公鑰）
struct KnownHostEntry: Equatable {
    let keyType: String
    let base64: String
    let marker: String?   // @revoked / @cert-authority
    let source: String
}

/// 以 `ssh-keygen -F` 查詢（唯讀），支援雜湊過的項目。
func lookupKnownHosts(pattern: String, files: [URL]) throws -> [KnownHostEntry] {
    var entries: [KnownHostEntry] = []
    for file in files {
        let r = try runProcess("/usr/bin/ssh-keygen", ["-F", pattern, "-f", file.path])
        // 找不到時 exit status 為 1，不是錯誤
        guard r.status == 0 else { continue }
        for line in r.stdout.split(separator: "\n") where !line.hasPrefix("#") {
            var fields = line.split(separator: " ").map(String.init)
            var marker: String?
            if let first = fields.first, first.hasPrefix("@") { marker = first; fields.removeFirst() }
            guard fields.count >= 3 else { continue }
            entries.append(KnownHostEntry(keyType: fields[1], base64: fields[2], marker: marker, source: file.lastPathComponent))
        }
    }
    return entries
}

enum HostKeyDecision: CustomStringConvertible {
    case known
    case mismatch(expectedTypes: [String])
    case unknownWithOtherTypes([String])
    case unknown
    case revoked

    var description: String {
        switch self {
        case .known: "已知（同類型、內容相同）"
        case let .mismatch(t): "不符！known_hosts 中同類型的 key 內容不同（\(t.joined(separator: ", "))）"
        case let .unknownWithOtherTypes(t): "未知，但此主機已有其他類型的已知金鑰：\(t.joined(separator: ", "))"
        case .unknown: "未知（完全沒有紀錄）"
        case .revoked: "此 key 已被標記為 @revoked"
        }
    }
}

/// 依 §3.4 判定規則（以伺服器實際提出的 key 類型為準）
func decide(offeredType: String, offeredBase64: String, entries: [KnownHostEntry]) -> HostKeyDecision {
    if entries.contains(where: { $0.marker == "@revoked" && $0.base64 == offeredBase64 }) { return .revoked }
    let plain = entries.filter { $0.marker == nil }
    let sameType = plain.filter { $0.keyType == offeredType }
    if sameType.contains(where: { $0.base64 == offeredBase64 }) { return .known }
    if !sameType.isEmpty { return .mismatch(expectedTypes: [offeredType]) }
    let others = Array(Set(plain.map(\.keyType))).sorted()
    if !others.isEmpty { return .unknownWithOtherTypes(others) }
    return .unknown
}

/// OpenSSH 格式的 SHA256 指紋
func sha256Fingerprint(base64: String) -> String {
    guard let blob = Data(base64Encoded: base64) else { return "SHA256:<invalid>" }
    let digest = SHA256.hash(data: blob)
    let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
    return "SHA256:\(b64)"
}

struct ObservedHostKey: Sendable {
    let keyType: String
    let base64: String
    let decisionText: String
    let accepted: Bool
}

/// Spike 用的 host key 驗證：已知才放行；其餘一律拒絕（Spike 不做 TOFU，也絕不 acceptAnything）。
final class SpikeHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let entries: [KnownHostEntry]
    let observed = Mutex<ObservedHostKey?>(nil)

    init(entries: [KnownHostEntry]) { self.entries = entries }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let openSSH = String(openSSHPublicKey: hostKey)
        let parts = openSSH.split(separator: " ").map(String.init)
        let type = parts.first ?? "?"
        let b64 = parts.count > 1 ? parts[1] : ""
        let decision = decide(offeredType: type, offeredBase64: b64, entries: entries)
        let accepted: Bool
        if case .known = decision { accepted = true } else { accepted = false }
        observed.withLock { $0 = ObservedHostKey(keyType: type, base64: b64, decisionText: decision.description, accepted: accepted) }
        if accepted {
            validationCompletePromise.succeed(())
        } else {
            validationCompletePromise.fail(SpikeError.hostKeyRejected("\(decision)；伺服器提出 \(type) \(sha256Fingerprint(base64: b64))"))
        }
    }
}
