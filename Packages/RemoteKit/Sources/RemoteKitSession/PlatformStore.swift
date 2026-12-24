import Foundation
import RemoteKitCore
import Synchronization

/// 持久化各主機偵測到的平台（§3.4「結果寫回 HostProfile 並持久化」）
public protocol PlatformStore: Sendable {
    func platform(for alias: String) -> HostPlatform?
    func setPlatform(_ platform: HostPlatform, for alias: String)
}

public final class InMemoryPlatformStore: PlatformStore {
    private let values = Mutex<[String: HostPlatform]>([:])
    public init() {}
    public func platform(for alias: String) -> HostPlatform? { values.withLock { $0[alias] } }
    public func setPlatform(_ platform: HostPlatform, for alias: String) { values.withLock { $0[alias] = platform } }
}

/// JSON 檔（預設 `~/Library/Application Support/RemoteFinder/platforms.json`）
public final class JSONPlatformStore: PlatformStore {
    public let url: URL
    private let values: Mutex<[String: HostPlatform]>
    private static let log = RemoteKitLog.logger("PlatformStore")

    public init(url: URL) {
        self.url = url
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: HostPlatform].self, from: $0) }
        values = Mutex(loaded ?? [:])
    }

    public static func standard() -> JSONPlatformStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return JSONPlatformStore(url: support.appendingPathComponent("RemoteFinder/platforms.json"))
    }

    public func platform(for alias: String) -> HostPlatform? { values.withLock { $0[alias] } }

    public func setPlatform(_ platform: HostPlatform, for alias: String) {
        let snapshot = values.withLock { v -> [String: HostPlatform] in
            v[alias] = platform
            return v
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(snapshot).write(to: url, options: .atomic)
        } catch {
            Self.log.error("無法寫入平台紀錄：\(error.localizedDescription, privacy: .public)")
        }
    }
}
