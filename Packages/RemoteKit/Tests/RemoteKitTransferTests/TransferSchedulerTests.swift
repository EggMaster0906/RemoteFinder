import Foundation
import Testing
@testable import RemoteKitTransfer

/// 讓測試控制何時結束的閘門
actor Gate {
    private var open = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        open = true
        for c in waiting { c.resume() }
        waiting.removeAll()
    }
}

/// 依序記錄事件
actor Recorder {
    private(set) var events: [String] = []
    func note(_ s: String) { events.append(s) }
}

@Suite("TransferScheduler")
struct TransferSchedulerTests {
    /// 佔住一個名額直到 gate 打開
    func occupy(_ s: TransferScheduler, _ priority: TransferPriority = .user, gate: Gate,
                recorder: Recorder? = nil, name: String = "") -> Task<Void, any Error> {
        Task {
            try await s.withSlot(priority: priority) {
                await recorder?.note(name)
                await gate.wait()
            }
        }
    }

    @Test func respectsConcurrencyLimit() async throws {
        let s = TransferScheduler(limit: 2, quickLookReserve: 0)
        let gate = Gate()
        let tasks = (0..<5).map { _ in occupy(s, gate: gate) }
        #expect(await waitUntil { let r = await s.runningCount, w = await s.waitingCount; return r == 2 && w == 3 })
        await gate.release()
        for t in tasks { try await t.value }
        #expect(await s.runningCount == 0)
    }

    @Test func higherPriorityGoesFirstThenFIFO() async throws {
        let s = TransferScheduler(limit: 1, quickLookReserve: 0)
        let hold = Gate(), rest = Gate()
        let recorder = Recorder()
        let first = occupy(s, gate: hold)
        #expect(await waitUntil { await s.runningCount == 1 })
        let p1 = occupy(s, .prefetch, gate: rest, recorder: recorder, name: "prefetch1")
        #expect(await waitUntil { await s.waitingCount == 1 })
        let p2 = occupy(s, .prefetch, gate: rest, recorder: recorder, name: "prefetch2")
        #expect(await waitUntil { await s.waitingCount == 2 })
        let u = occupy(s, .user, gate: rest, recorder: recorder, name: "user")
        #expect(await waitUntil { await s.waitingCount == 3 })
        await rest.release()
        await hold.release()
        for t in [first, p1, p2, u] { try await t.value }
        #expect(await recorder.events == ["user", "prefetch1", "prefetch2"])
    }

    @Test func quickLookUsesReservedSlot() async throws {
        let s = TransferScheduler(limit: 1, quickLookReserve: 1)
        let gate = Gate()
        let user = occupy(s, .user, gate: gate)
        #expect(await waitUntil { await s.runningCount == 1 })
        // 一般名額已滿，Quick Look 用保留名額立即開始
        let ql = occupy(s, .quickLook, gate: gate)
        #expect(await waitUntil { await s.runningCount == 2 })
        // 保留名額也滿了：第二個 Quick Look 與使用者操作都要等
        let ql2 = occupy(s, .quickLook, gate: gate)
        let user2 = occupy(s, .user, gate: gate)
        #expect(await waitUntil { await s.waitingCount == 2 })
        #expect(await s.runningCount == 2)
        await gate.release()
        for t in [user, ql, ql2, user2] { try await t.value }
    }

    @Test func prefetchCannotUseReservedSlot() async throws {
        let s = TransferScheduler(limit: 1, quickLookReserve: 1)
        let gate = Gate()
        let user = occupy(s, .user, gate: gate)
        #expect(await waitUntil { await s.runningCount == 1 })
        let prefetch = occupy(s, .prefetch, gate: gate)
        #expect(await waitUntil { await s.waitingCount == 1 })
        #expect(await s.runningCount == 1)
        await gate.release()
        try await user.value
        try await prefetch.value
    }

    @Test func cancellingWhileWaitingLeavesQueue() async throws {
        let s = TransferScheduler(limit: 1, quickLookReserve: 0)
        let gate = Gate()
        let holder = occupy(s, gate: gate)
        #expect(await waitUntil { await s.runningCount == 1 })
        let waiter = Task {
            try await s.withSlot(priority: .user) { "ran" }
        }
        #expect(await waitUntil { await s.waitingCount == 1 })
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(await s.waitingCount == 0)
        await gate.release()
        try await holder.value
        #expect(await s.runningCount == 0)
    }

    @Test func promoteWhileWaiting() async throws {
        let s = TransferScheduler(limit: 1, quickLookReserve: 0)
        let hold = Gate(), rest = Gate()
        let recorder = Recorder()
        let first = occupy(s, gate: hold)
        #expect(await waitUntil { await s.runningCount == 1 })
        let a = occupy(s, .prefetch, gate: rest, recorder: recorder, name: "a")
        #expect(await waitUntil { await s.waitingCount == 1 })
        let request = SlotRequest(priority: .prefetch)
        let b = Task {
            try await s.withSlot(request) {
                await recorder.note("b")
                await rest.wait()
            }
        }
        #expect(await waitUntil { await s.waitingCount == 2 })
        await s.promote(request, to: .quickLook)
        #expect(request.priority == .quickLook)
        // 不會降低
        await s.promote(request, to: .prefetch)
        #expect(request.priority == .quickLook)
        await rest.release()
        await hold.release()
        for t in [first, a, b] { try await t.value }
        #expect(await recorder.events == ["b", "a"])
    }
}
