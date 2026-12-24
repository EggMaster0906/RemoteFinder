import Foundation
import RemoteKitCore

/// 一項傳輸的身分
public struct TransferID: Hashable, Sendable, CustomStringConvertible {
    let raw = UUID()
    init() {}
    public var description: String { raw.uuidString }
}

/// 傳輸面板顯示的一項傳輸（F10）。由 `TransferEngine` 產生，UI 只讀取。
public struct TransferRecord: Identifiable, Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// 等待名額
        case queued
        /// 資料夾：列出內容、計算總量中
        case scanning
        case running
        case completed
        case failed(String)
        case cancelled

        /// 已結束（完成、失敗或取消）
        public var isFinished: Bool {
            switch self {
            case .completed, .failed, .cancelled: true
            case .queued, .scanning, .running: false
            }
        }

        /// 可以重試：失敗或被取消
        public var isRetryable: Bool {
            switch self {
            case .failed, .cancelled: true
            default: false
            }
        }
    }

    public let id: TransferID
    public let alias: String
    /// 下載的遠端來源。上傳項目則記錄原先要求的遠端位置。
    public let source: RemotePath
    /// 上傳目的地；保留兩者時，完成後更新為實際使用的路徑。
    public internal(set) var uploadDestination: RemotePath?
    public internal(set) var warning: String?
    /// 傳輸的是資料夾（遞迴）
    public internal(set) var isDirectory: Bool
    /// 遠端名稱（顯示用）
    public let displayName: String
    /// 下載的本機目的地或上傳的本機來源。下載完成時為實際寫入的位置。
    public internal(set) var destination: URL
    public internal(set) var state: State
    /// 總大小；資料夾在列出完成前為 nil
    public internal(set) var totalBytes: UInt64?
    public internal(set) var transferredBytes: UInt64 = 0
    /// 資料夾內的檔案數（單一檔案為 1）
    public internal(set) var totalFiles = 1
    public internal(set) var completedFiles = 0
    /// 略過的項目（非 UTF-8 檔名、指向資料夾的 symlink、本機大小寫衝突…），顯示用的相對路徑
    public internal(set) var skipped: [String] = []
    /// 最近幾秒的平均速度（bytes／秒）；剛開始或已結束時為 nil
    public internal(set) var bytesPerSecond: Double?
    /// 第幾次嘗試（重試會遞增）
    public internal(set) var attempt = 1

    /// 0...1；總量未知時為 nil
    public var fractionCompleted: Double? {
        guard let totalBytes else { return nil }
        if state == .completed { return 1 }
        guard totalBytes > 0 else { return state == .running ? 0 : nil }
        return min(1, Double(transferredBytes) / Double(totalBytes))
    }

    /// 預估剩餘秒數
    public var secondsRemaining: Double? {
        guard state == .running, let totalBytes, let speed = bytesPerSecond, speed > 0,
              totalBytes >= transferredBytes else { return nil }
        return Double(totalBytes - transferredBytes) / speed
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.isDirectory == b.isDirectory && a.destination == b.destination && a.state == b.state
            && a.totalBytes == b.totalBytes && a.transferredBytes == b.transferredBytes
            && a.totalFiles == b.totalFiles && a.completedFiles == b.completedFiles
            && a.skipped == b.skipped && a.uploadDestination == b.uploadDestination && a.warning == b.warning
            && a.bytesPerSecond == b.bytesPerSecond && a.attempt == b.attempt
    }
}

/// 以最近一段時間的取樣計算速度（純邏輯，可測試）
struct SpeedMeter: Sendable {
    /// 取樣保留的時間長度（秒）
    var window: Double = 5
    private var samples: [(time: Double, bytes: UInt64)] = []

    init(window: Double = 5) { self.window = window }

    mutating func reset() { samples.removeAll() }

    /// 加入取樣並回傳目前速度；時間跨度不足 0.5 秒時為 nil
    mutating func record(time: Double, bytes: UInt64) -> Double? {
        if let last = samples.last, bytes < last.bytes { samples.removeAll() }
        samples.append((time, bytes))
        while let first = samples.first, time - first.time > window, samples.count > 2 { samples.removeFirst() }
        guard let first = samples.first, time - first.time >= 0.5 else { return nil }
        return Double(bytes - first.bytes) / (time - first.time)
    }
}
