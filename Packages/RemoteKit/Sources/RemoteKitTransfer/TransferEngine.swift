import Foundation
import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession
import Synchronization

public enum TransferError: Error, Equatable, Sendable, LocalizedError {
    /// 傳輸途中連線中斷或尚未連線（F12：標記失敗，可手動重試）
    case connectionLost(alias: String)
    case localFile(path: String, message: String)
    /// 遠端項目無法下載（例如裝置檔）
    case unsupportedItem(String)

    public var errorDescription: String? {
        switch self {
        case let .connectionLost(alias): "與「\(alias)」的連線中斷，恢復連線後可重試"
        case let .localFile(path, message): "無法寫入本機檔案：\(path)（\(message)）"
        case let .unsupportedItem(name): "無法下載「\(name)」：不是檔案或資料夾"
        }
    }
}

/// 傳輸佇列（§3.4 TransferEngine、F9、F10、F12、F13）
///
/// - 每項傳輸透過共用的 `TransferScheduler` 取得名額（使用者操作的優先權最高，並行上限預設 3）。
/// - 先寫入與目的地同一磁碟的暫存位置，完成後才搬到目的地（atomic move）；
///   目的地已有同名項目時改名為「名稱 2」，絕不覆寫。
/// - 取消或失敗時刪除不完整的本機檔案；失敗（含斷線）與取消的項目可重試，重試從頭開始。
/// - 資料夾遞迴下載：先列出全部內容計算總量，再以有上限的並行逐檔下載，整個資料夾算一項傳輸。
public actor TransferEngine {
    public struct Configuration: Sendable {
        /// 資料夾內同時下載的檔案數
        public var folderConcurrency = 4
        /// 傳輸進行中更新進度與速度的間隔
        public var progressInterval: Duration = .milliseconds(500)
        /// 開始傳輸時主機正在（重新）連線，最多等待這麼久
        public var connectionWait: Duration = .seconds(20)
        public init() {}
    }

    private enum Work {
        case download(RemoteItem)
        case upload(UploadJob)
    }

    private struct Job {
        var record: TransferRecord
        let work: Work
        let session: HostSession
        let requestedDestination: URL
        let counter = ProgressCounter()
        var meter = SpeedMeter()
        var task: Task<Void, Never>?
        var finishWaiters: [CheckedContinuation<TransferRecord, Never>] = []
    }

    public nonisolated let scheduler: TransferScheduler
    private let configuration: Configuration
    private var jobs: [TransferID: Job] = [:]
    private var order: [TransferID] = []
    private var observers: [UUID: AsyncStream<[TransferRecord]>.Continuation] = [:]
    private var ticker: Task<Void, Never>?
    private let clock = ContinuousClock()
    private let startInstant = ContinuousClock.now

    static let log = RemoteKitLog.logger("TransferEngine")

    public init(scheduler: TransferScheduler = TransferScheduler(), configuration: Configuration = Configuration()) {
        self.scheduler = scheduler
        self.configuration = configuration
    }

    // MARK: 查詢

    /// 依加入順序的所有傳輸
    public var records: [TransferRecord] { order.compactMap { jobs[$0]?.record } }

    public func record(_ id: TransferID) -> TransferRecord? { jobs[id]?.record }

    /// 目前的清單與之後的每次變化
    public func updates() -> AsyncStream<[TransferRecord]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[TransferRecord]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(records)
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    /// 等待目前這次嘗試結束，回傳結束時的紀錄（file promise 的完成通知用）
    public func waitUntilFinished(_ id: TransferID) async -> TransferRecord? {
        guard let job = jobs[id] else { return nil }
        if job.record.state.isFinished { return job.record }
        return await withCheckedContinuation { continuation in
            jobs[id]?.finishWaiters.append(continuation)
        }
    }

    // MARK: 操作

    /// 把遠端檔案或資料夾下載到 `destination`（含檔名的完整路徑）
    @discardableResult
    public func download(_ item: RemoteItem, alias: String, session: HostSession, to destination: URL) -> TransferID {
        let id = TransferID()
        let name = item.name?.display ?? item.path.displayString
        let record = TransferRecord(id: id, alias: alias, source: item.path, isDirectory: item.kind == .directory,
                                    displayName: name, destination: destination, state: .queued,
                                    totalBytes: item.kind == .file ? item.size : nil)
        jobs[id] = Job(record: record, work: .download(item), session: session, requestedDestination: destination)
        return enqueue(id)
    }

    @discardableResult
    public func upload(_ local: URL, to directory: RemotePath, alias: String, session: HostSession,
                       resolveConflict: @escaping @Sendable (UploadConflict) async throws -> UploadConflict.Resolution,
                       remoteDidChange: @escaping @Sendable () async -> Void = {}) throws -> TransferID {
        try RemoteFileOperations.validateDirectory(directory)
        let name = try RemoteFileOperations.name(local.lastPathComponent, on: directory.platform)
        let target = directory.appending(name)
        let id = TransferID()
        let record = TransferRecord(id: id, alias: alias, source: target, uploadDestination: target,
                                    isDirectory: local.hasDirectoryPath, displayName: name.display,
                                    destination: local, state: .queued)
        let upload = UploadJob(local: local, directory: directory, target: target, resolveConflict: resolveConflict,
                               remoteDidChange: remoteDidChange)
        jobs[id] = Job(record: record, work: .upload(upload), session: session, requestedDestination: local)
        return enqueue(id)
    }

    private func enqueue(_ id: TransferID) -> TransferID {
        order.append(id)
        start(id)
        publish()
        return id
    }

    public func cancel(_ id: TransferID) {
        jobs[id]?.task?.cancel()
    }

    /// 取消所有未結束的傳輸
    public func cancelAll() {
        for job in jobs.values where !job.record.state.isFinished { job.task?.cancel() }
    }

    /// 重試失敗或已取消的項目（從頭開始）
    public func retry(_ id: TransferID) {
        guard var job = jobs[id], job.record.state.isRetryable else { return }
        job.record.attempt += 1
        job.record.state = .queued
        job.record.destination = job.requestedDestination
        job.record.transferredBytes = 0
        job.record.completedFiles = 0
        job.record.skipped = []
        job.record.warning = nil
        job.record.bytesPerSecond = nil
        if job.record.isDirectory || job.record.uploadDestination != nil { job.record.totalBytes = nil }
        job.counter.reset()
        job.meter.reset()
        jobs[id] = job
        start(id)
        publish()
    }

    /// 從清單移除已結束的項目
    public func clearFinished() {
        let finished = Set(jobs.filter { $0.value.record.state.isFinished }.keys)
        guard !finished.isEmpty else { return }
        for id in finished { jobs[id] = nil }
        order.removeAll { finished.contains($0) }
        publish()
    }

    // MARK: 執行

    private func start(_ id: TransferID) {
        guard let job = jobs[id] else { return }
        let attempt = job.record.attempt, alias = job.record.alias
        let scheduler = scheduler
        jobs[id]?.task = Task { [weak self] in
            do {
                let final = try await scheduler.withSlot(priority: .user) { [weak self] () async throws -> URL in
                    guard let self else { throw CancellationError() }
                    return try await self.perform(id, attempt: attempt)
                }
                await self?.finish(id, attempt: attempt, state: .completed, destination: final)
            } catch is CancellationError {
                await self?.finish(id, attempt: attempt, state: .cancelled)
            } catch {
                await self?.finish(id, attempt: attempt, state: .failed(Self.message(for: error, alias: alias)))
            }
        }
    }

    /// 在名額內執行一次傳輸，回傳本機路徑
    private func perform(_ id: TransferID, attempt: Int) async throws -> URL {
        guard let job = jobs[id], job.record.attempt == attempt else { throw CancellationError() }
        let session = job.session, counter = job.counter, destination = job.requestedDestination
        // 重試是使用者明確的操作：主機已斷線就先連線；正在（重新）連線則等它完成
        await Self.waitForConnection(session, connectIfNeeded: attempt > 1, timeout: connectionWait)
        switch job.work {
        case let .download(item):
            return try await performDownload(item, id: id, attempt: attempt, session: session,
                                             counter: counter, destination: destination)
        case let .upload(upload):
            update(id, attempt) { $0.state = .scanning }
            let plan = try UploadPlan.scan(upload.local, platform: upload.directory.platform)
            update(id, attempt) {
                $0.state = .running
                $0.isDirectory = plan.isDirectory
                $0.totalBytes = plan.totalBytes
                $0.totalFiles = plan.files.count
            }
            let concurrency = configuration.folderConcurrency
            let result = try await session.withTransport {
                try await upload.perform(plan, using: $0, counter: counter, concurrency: concurrency)
            }
            update(id, attempt) {
                $0.uploadDestination = result.path
                $0.warning = result.warning
                if result.skipped { $0.skipped = [$0.displayName] }
            }
            if !result.skipped { await upload.remoteDidChange() }
            return destination
        }
    }

    private func performDownload(_ source: RemoteItem, id: TransferID, attempt: Int, session: HostSession,
                                 counter: ProgressCounter, destination: URL) async throws -> URL {
        var item = source
        if item.kind == .symlink {
            let target = try await session.withTransport { [path = item.path] in try await $0.stat(path) }
            item = RemoteItem(path: item.path, kind: target.kind, size: target.size, modified: target.modified,
                              permissions: target.permissions)
        }
        switch item.kind {
        case .file:
            update(id, attempt) {
                $0.state = .running
                $0.isDirectory = false
                if let size = item.size { $0.totalBytes = size }
            }
            return try await Self.downloadFile(item.path, session: session, to: destination, counter: counter)
        case .directory:
            update(id, attempt) {
                $0.state = .scanning
                $0.isDirectory = true
            }
            let plan = try await FolderPlan.scan(item.path, session: session)
            update(id, attempt) {
                $0.state = .running
                $0.totalBytes = plan.totalBytes
                $0.totalFiles = plan.files.count
                $0.skipped = plan.skipped
            }
            return try await Self.downloadFolder(plan, session: session, to: destination, counter: counter,
                                                 concurrency: configuration.folderConcurrency)
        case .symlink, .other:
            throw TransferError.unsupportedItem(item.name?.display ?? item.path.displayString)
        }
    }

    private var connectionWait: Duration { configuration.connectionWait }

    /// 等待主機連線完成。連線中或重連中時等到結果（或逾時）；`connectIfNeeded` 時對已斷線的主機發起連線。
    /// 不論結果如何都會返回，之後的操作若仍未連線會以「連線中斷」失敗。
    static func waitForConnection(_ session: HostSession, connectIfNeeded: Bool, timeout: Duration) async {
        switch await session.state {
        case .connected, .awaitingTrust:
            return
        case .disconnected, .failed:
            guard connectIfNeeded else { return }
            await session.connect()
        case .connecting, .reconnecting:
            break
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await state in await session.states() {
                    switch state {
                    case .connecting, .reconnecting: continue
                    default: return
                    }
                }
            }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
    }

    private func update(_ id: TransferID, _ attempt: Int, _ change: (inout TransferRecord) -> Void) {
        guard var job = jobs[id], job.record.attempt == attempt else { return }
        change(&job.record)
        jobs[id] = job
        publish()
        startTickerIfNeeded()
    }

    private func finish(_ id: TransferID, attempt: Int, state: TransferRecord.State, destination: URL? = nil) {
        guard var job = jobs[id], job.record.attempt == attempt else { return }
        job.record.state = state
        job.record.bytesPerSecond = nil
        job.record.transferredBytes = job.counter.bytes
        job.record.completedFiles = job.counter.files
        if let destination { job.record.destination = destination }
        job.task = nil
        let waiters = job.finishWaiters
        job.finishWaiters = []
        jobs[id] = job
        let operation = job.record.uploadDestination == nil ? "下載" : "上傳"
        switch state {
        case .completed:
            Self.log.info("\(operation, privacy: .public)完成：\(job.record.displayName, privacy: .private)（\(job.record.transferredBytes) bytes）")
        case let .failed(message):
            Self.log.error("\(operation, privacy: .public)失敗：\(job.record.displayName, privacy: .private)：\(message, privacy: .public)")
        default:
            break
        }
        for waiter in waiters { waiter.resume(returning: job.record) }
        publish()
    }

    static func message(for error: any Error, alias: String) -> String {
        if let e = error as? TransportError {
            switch e {
            case .connectionLost, .notConnected, .timedOut:
                return TransferError.connectionLost(alias: alias).localizedDescription
            default:
                break
            }
        }
        return error.localizedDescription
    }

    // MARK: 進度

    private func publish() {
        let snapshot = records
        for continuation in observers.values { continuation.yield(snapshot) }
    }

    private func startTickerIfNeeded() {
        guard ticker == nil else { return }
        let interval = configuration.progressInterval
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, await self.tick() else { return }
            }
        }
    }

    /// 更新進行中項目的進度與速度；沒有進行中的項目時回傳 false 讓計時器停止
    private func tick() -> Bool {
        let elapsed = startInstant.duration(to: clock.now)
        let time = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        var active = false
        var changed = false
        for id in order {
            guard var job = jobs[id] else { continue }
            switch job.record.state {
            case .running:
                active = true
                let bytes = job.counter.bytes
                job.record.transferredBytes = bytes
                job.record.completedFiles = job.counter.files
                job.record.bytesPerSecond = job.meter.record(time: time, bytes: bytes)
                jobs[id] = job
                changed = true
            case .queued, .scanning:
                active = true
            default:
                break
            }
        }
        if changed { publish() }
        if !active { ticker = nil }
        return active
    }

    // MARK: 本機檔案

    /// 單一檔案：下載到同一磁碟的暫存位置，完成後搬到目的地
    static func downloadFile(_ path: RemotePath, session: HostSession, to destination: URL,
                             counter: ProgressCounter) async throws -> URL {
        let staging = try StagingArea(near: destination)
        defer { staging.remove() }
        let staged = staging.url.appending(path: destination.lastPathComponent, directoryHint: .notDirectory)
        try await session.withTransport { transport in
            try await transport.download(path, to: staged, progress: { counter.setBytes($0) })
        }
        try Task.checkCancellation()
        counter.addFiles(1)
        return try place(staged, at: destination)
    }

    /// 資料夾：在暫存位置重建整個樹，全部完成後一次搬到目的地
    static func downloadFolder(_ plan: FolderPlan, session: HostSession, to destination: URL,
                               counter: ProgressCounter, concurrency: Int) async throws -> URL {
        let staging = try StagingArea(near: destination)
        defer { staging.remove() }
        let root = staging.url.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        let fm = FileManager()
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for directory in plan.directories {
                try fm.createDirectory(at: directory.localURL(under: root), withIntermediateDirectories: true)
            }
        } catch {
            throw TransferError.localFile(path: destination.path, message: error.localizedDescription)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending = plan.files[...]
            func schedule() {
                guard let file = pending.popFirst() else { return }
                let local = file.localURL(under: root)
                group.addTask {
                    let last = Mutex<UInt64>(0)
                    try await session.withTransport { transport in
                        try await transport.download(file.remote, to: local, progress: { value in
                            let delta = last.withLock { previous in
                                defer { previous = value }
                                return value &- previous
                            }
                            counter.addBytes(delta)
                        })
                    }
                    counter.addFiles(1)
                }
            }
            for _ in 0..<max(1, concurrency) { schedule() }
            while try await group.next() != nil {
                try Task.checkCancellation()
                schedule()
            }
        }
        try Task.checkCancellation()
        return try place(root, at: destination)
    }

    /// 把暫存的項目搬到目的地；同名項目已存在時改用「名稱 2」「名稱 3」…（同 Finder）
    static func place(_ staged: URL, at destination: URL) throws -> URL {
        let fm = FileManager()
        var candidate = destination
        for n in 2...10_000 {
            if !fm.fileExists(atPath: candidate.path) {
                do {
                    try fm.moveItem(at: staged, to: candidate)
                    return candidate
                } catch CocoaError.fileWriteFileExists {
                    // 搬移前一刻被別人建立：換下一個名稱
                } catch {
                    throw TransferError.localFile(path: candidate.path, message: error.localizedDescription)
                }
            }
            candidate = uniqueName(destination, n)
        }
        throw TransferError.localFile(path: destination.path, message: "找不到可用的檔名")
    }

    /// 「a.txt」→「a 2.txt」；「a.tar.gz」→「a 2.tar.gz」；「folder」→「folder 2」；「.bashrc」→「.bashrc 2」（同 Finder）
    static func uniqueName(_ url: URL, _ n: Int) -> URL {
        let name = numberedName(url.lastPathComponent, extension: url.pathExtension, number: n, countBy: { $0.utf16.count })
        return url.deletingLastPathComponent().appending(path: name, directoryHint: .notDirectory)
    }

    static func numberedName(_ name: String, extension ext: String, number n: Int,
                             countBy length: (String) -> Int) -> String {
        var base = name, suffix = ""
        let hiddenWithoutExtension = name.hasPrefix(".") && name.dropFirst().firstIndex(of: ".") == nil
        if !ext.isEmpty, !hiddenWithoutExtension {
            base = String(name.dropLast(ext.count + 1))
            suffix = ".\(ext)"
            if base.count > 4, base.lowercased().hasSuffix(".tar") {
                suffix = String(base.suffix(4)) + suffix
                base.removeLast(4)
            }
        }
        let number = " \(n)"
        let limit = 255
        if length(base + number + suffix) <= limit { return base + number + suffix }
        if length(number + suffix) >= limit {
            base = name
            suffix = ""
        }
        var remaining = limit - length(number + suffix)
        let prefix = base.prefix { character in
            remaining -= length(String(character))
            return remaining >= 0
        }
        return prefix + number + suffix
    }
}

// MARK: - 內部型別

/// 傳輸進度計數（由 transport 的進度回呼寫入，計時器讀取）
final class ProgressCounter: Sendable {
    private struct Values { var bytes: UInt64 = 0; var files = 0 }
    private let values = Mutex(Values())

    var bytes: UInt64 { values.withLock { $0.bytes } }
    var files: Int { values.withLock { $0.files } }
    func setBytes(_ value: UInt64) { values.withLock { $0.bytes = value } }
    func addBytes(_ delta: UInt64) { values.withLock { $0.bytes &+= delta } }
    func addFiles(_ count: Int) { values.withLock { $0.files += count } }
    func reset() { values.withLock { $0 = Values() } }
}

/// 與目的地同一磁碟的暫存資料夾，讓最後的搬移是 rename（atomic）
struct StagingArea {
    let url: URL

    init(near destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        do {
            url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: parent, create: true)
        } catch {
            throw TransferError.localFile(path: parent.path, message: error.localizedDescription)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}
