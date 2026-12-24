import Foundation
import RemoteKitCore
import Synchronization

/// 傳輸的優先權（§3.4）：使用者明確操作 > Quick Look 立即需求 > 選取預取
public enum TransferPriority: Int, Sendable, Comparable, CaseIterable {
    case prefetch = 0
    case quickLook = 1
    case user = 2

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// 一次取得名額的請求。優先權可在等待前或等待中提高（例如預取中的檔案被 Quick Look 要求）。
public final class SlotRequest: Sendable {
    private let value: Mutex<TransferPriority>

    public init(priority: TransferPriority) {
        value = Mutex(priority)
    }

    public var priority: TransferPriority { value.withLock { $0 } }

    /// 只會提高，不會降低；回傳是否有改變
    @discardableResult
    func raise(to priority: TransferPriority) -> Bool {
        value.withLock {
            guard $0 < priority else { return false }
            $0 = priority
            return true
        }
    }
}

/// 傳輸的並行上限與優先權排程（§3.4 TransferEngine）
///
/// - 同時最多 `limit` 項；等待中的請求依優先權、同優先權依先來後到取得名額。
/// - `.quickLook` 另有 `quickLookReserve` 個保留名額：使用者的大檔下載佔滿名額時，
///   預覽仍可立即開始（設計原則：「找到檔案 → 看到內容」的路徑不被拖慢）。
/// - 等待中被取消會立即離開佇列並拋出 `CancellationError`。
public actor TransferScheduler {
    public nonisolated let limit: Int
    public nonisolated let quickLookReserve: Int

    private struct Waiter {
        let request: SlotRequest
        let order: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var running = 0
    private var waiters: [Waiter] = []
    private var nextOrder = 0

    public init(limit: Int = 3, quickLookReserve: Int = 1) {
        self.limit = max(1, limit)
        self.quickLookReserve = max(0, quickLookReserve)
    }

    /// 目前執行中的數量（測試與除錯用）
    public var runningCount: Int { running }
    public var waitingCount: Int { waiters.count }

    /// 取得名額後執行 `body`，結束（含拋錯、取消）時歸還名額
    public func withSlot<T: Sendable>(priority: TransferPriority,
                                      _ body: @Sendable () async throws -> T) async throws -> T {
        try await withSlot(SlotRequest(priority: priority), body)
    }

    public func withSlot<T: Sendable>(_ request: SlotRequest,
                                      _ body: @Sendable () async throws -> T) async throws -> T {
        try await acquire(request)
        defer { release() }
        try Task.checkCancellation()
        return try await body()
    }

    /// 提高請求的優先權；請求正在等待時立即重新排程
    public func promote(_ request: SlotRequest, to priority: TransferPriority) {
        guard request.raise(to: priority) else { return }
        grant()
    }

    // MARK: 內部

    private func acquire(_ request: SlotRequest) async throws {
        try Task.checkCancellation()
        // 有人在等待時代表一般名額已滿；只有 Quick Look 能用保留名額插隊
        if waiters.isEmpty || request.priority == .quickLook, canStart(request.priority) {
            running += 1
            return
        }
        let id = ObjectIdentifier(request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                waiters.append(Waiter(request: request, order: nextOrder, continuation: continuation))
                nextOrder += 1
                grant()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func release() {
        running -= 1
        grant()
    }

    private func canStart(_ priority: TransferPriority) -> Bool {
        running < limit || (priority == .quickLook && running < limit + quickLookReserve)
    }

    /// 依優先權、先來後到交出名額
    private func grant() {
        while !waiters.isEmpty {
            let ordered = waiters.indices.sorted {
                (waiters[$0].request.priority, -waiters[$0].order) > (waiters[$1].request.priority, -waiters[$1].order)
            }
            // 一般名額給最優先者；只剩保留名額時給最早的 Quick Look 請求
            guard let index = ordered.first(where: { canStart(waiters[$0].request.priority) }) else { return }
            let waiter = waiters.remove(at: index)
            running += 1
            waiter.continuation.resume()
        }
    }

    private func cancelWaiter(_ id: ObjectIdentifier) {
        guard let index = waiters.firstIndex(where: { ObjectIdentifier($0.request) == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
