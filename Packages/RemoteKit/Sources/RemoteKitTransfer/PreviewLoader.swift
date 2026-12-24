import Foundation
import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession

public enum PreviewError: Error, Equatable, Sendable, LocalizedError {
    /// 選取的是資料夾（或指向資料夾的 symlink）
    case notAFile(String)

    public var errorDescription: String? {
        switch self {
        case let .notAFile(path): "這是資料夾，無法預覽：\(path)"
        }
    }
}

/// 取得遠端檔案的最新本機副本（F6、F7、F8 共用）
///
/// 每次都先 `stat` 遠端檔案取得 `mtime + size`：相符就用快取，否則重新下載，
/// 因此遠端修改後再次預覽一定取得新版。`stat` 因斷線失敗時退回既有的副本。
///
/// 同一個檔案同時有多個請求（例如預取與 Quick Look）時只下載一次；
/// 所有等待者都取消後才取消下載。
public actor PreviewLoader {
    public nonisolated let cache: PreviewCache

    /// 與 `TransferEngine` 共用的名額（§3.4 優先權：使用者操作 > Quick Look > 選取預取）
    public nonisolated let scheduler: TransferScheduler

    private struct Flight {
        let id = UUID()
        let task: Task<URL, any Error>
        let request: SlotRequest
        var waiters: Set<UUID> = []
    }

    private var flights: [PreviewCacheKey: Flight] = [:]

    static let log = RemoteKitLog.logger("PreviewLoader")

    public init(cache: PreviewCache, scheduler: TransferScheduler = TransferScheduler()) {
        self.cache = cache
        self.scheduler = scheduler
    }

    /// 正在下載的檔案數（測試與除錯用）
    public var activeDownloads: Int { flights.count }

    /// - Parameter priority: Quick Look 與開啟檔案為 `.quickLook`，選取預取為 `.prefetch`。
    ///   同一檔案已在等待名額時，較高的優先權會套用到那次下載。
    public func localCopy(of path: RemotePath, alias: String, session: HostSession,
                          priority: TransferPriority = .quickLook) async throws -> URL {
        let key = PreviewCacheKey(alias: alias, path: path)
        if let existing = flights[key] {
            await scheduler.promote(existing.request, to: priority)
            // promote 期間其他等待者可能都已離開（下載被取消）：重新開始
            if flights[key]?.id != existing.id {
                return try await localCopy(of: path, alias: alias, session: session, priority: priority)
            }
        } else {
            let cache = cache, scheduler = scheduler, request = SlotRequest(priority: priority)
            flights[key] = Flight(task: Task {
                try await Self.fetch(key, session: session, cache: cache, scheduler: scheduler, request: request)
            }, request: request)
        }
        let waiter = UUID()
        flights[key]!.waiters.insert(waiter)
        let flightID = flights[key]!.id
        let task = flights[key]!.task
        defer { leave(key, flightID, waiter) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.leave(key, flightID, waiter) }
        }
    }

    /// 等待者離開（完成或取消）。最後一位離開時：下載未完成就取消，並移除紀錄。
    private func leave(_ key: PreviewCacheKey, _ flightID: UUID, _ waiter: UUID) {
        guard var flight = flights[key], flight.id == flightID,
              flight.waiters.remove(waiter) != nil else { return }
        if flight.waiters.isEmpty {
            flight.task.cancel()
            flights[key] = nil
        } else {
            flights[key] = flight
        }
    }

    static func fetch(_ key: PreviewCacheKey, session: HostSession, cache: PreviewCache,
                      scheduler: TransferScheduler, request: SlotRequest) async throws -> URL {
        let path = key.path
        let remote: RemoteItem
        do {
            remote = try await session.withTransport { try await $0.stat(path) }
        } catch {
            if indicatesOffline(error), let stale = await cache.anyCachedFile(for: key) {
                log.info("離線，使用既有的快取副本")
                return stale
            }
            throw error
        }
        guard remote.kind != .directory else { throw PreviewError.notAFile(path.displayString) }
        let version = RemoteFileVersion(remote)
        if let version, let hit = await cache.cachedFile(for: key, version: version) { return hit }
        try Task.checkCancellation()
        // 伺服器未提供 mtime／size 時無法驗證，一律重新下載
        let stored = version ?? RemoteFileVersion(size: remote.size ?? 0, modified: .distantPast)
        return try await cache.store(key, version: stored, fileName: PreviewCache.localFileName(for: path)) { local in
            try await scheduler.withSlot(request) {
                try await session.withTransport { try await $0.download(path, to: local, progress: { _ in }) }
            }
        }
    }

    static func indicatesOffline(_ error: any Error) -> Bool {
        guard let e = error as? TransportError else { return false }
        switch e {
        case .notConnected, .connectionLost, .timedOut, .connectionFailed: return true
        default: return false
        }
    }
}
