import Foundation
import Observation
import RemoteKitCore

/// 傳輸面板的狀態（F10）。觀察 `TransferEngine` 的更新，並把 UI 的操作轉給它。
@MainActor
@Observable
public final class TransferListModel {
    @ObservationIgnored public let engine: TransferEngine

    /// 依加入順序
    public private(set) var records: [TransferRecord] = []
    /// 每次有新的傳輸加入就遞增（UI 據此自動打開面板，同 Safari 的下載項目）
    public private(set) var additions = 0

    @ObservationIgnored private var observer: Task<Void, Never>?

    public init(engine: TransferEngine) {
        self.engine = engine
    }

    deinit { observer?.cancel() }

    /// 開始觀察（可重複呼叫）
    public func start() {
        guard observer == nil else { return }
        let engine = engine
        observer = Task { [weak self] in
            for await records in await engine.updates() {
                guard let self else { return }
                self.apply(records)
            }
        }
    }

    func apply(_ new: [TransferRecord]) {
        let known = Set(records.map(\.id))
        if new.contains(where: { !known.contains($0.id) }) { additions += 1 }
        records = new
    }

    // MARK: 摘要

    /// 尚未結束的項目數（「剩餘 N 項」）
    public var remainingCount: Int { records.filter { !$0.state.isFinished }.count }
    public var hasFinished: Bool { records.contains { $0.state.isFinished } }
    public var failedCount: Int { records.filter { if case .failed = $0.state { true } else { false } }.count }

    /// 進行中項目的整體進度（工具列按鈕用）；沒有進行中的項目或總量未知時為 nil
    public var overallFraction: Double? {
        let active = records.filter { !$0.state.isFinished }
        guard !active.isEmpty else { return nil }
        var total: UInt64 = 0, done: UInt64 = 0
        for record in active {
            guard let size = record.totalBytes else { return nil }
            total += size
            done += min(record.transferredBytes, size)
        }
        return total == 0 ? nil : Double(done) / Double(total)
    }

    // MARK: 操作

    public func cancel(_ id: TransferID) { Task { await engine.cancel(id) } }
    public func cancelAll() { Task { await engine.cancelAll() } }
    public func retry(_ id: TransferID) { Task { await engine.retry(id) } }
    public func clearFinished() { Task { await engine.clearFinished() } }
}
