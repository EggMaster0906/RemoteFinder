import Foundation

public struct ProcessOutput: Sendable, Equatable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

public enum ProcessRunnerError: Error, Equatable, Sendable, LocalizedError {
    case timedOut(executable: String)

    public var errorDescription: String? {
        switch self {
        case let .timedOut(executable): "執行 \(executable) 逾時"
        }
    }
}

/// 執行本機子程序（`ssh -G`、`ssh-keygen -F`）。可注入以便測試。
public protocol ProcessRunner: Sendable {
    func run(_ executable: URL, arguments: [String], timeout: Duration) async throws -> ProcessOutput
}

/// 以 `Process` 實作；不使用 DispatchQueue，輸出以 `FileHandle.bytes` 非同步讀取。
public struct SystemProcessRunner: ProcessRunner {
    public init() {}

    public func run(_ executable: URL, arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exits = AsyncStream<Int32> { continuation in
            process.terminationHandler = { finished in
                continuation.yield(finished.terminationStatus)
                continuation.finish()
            }
        }
        try process.run()
        let box = ProcessBox(process)
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            box.terminate()
        }
        defer { watchdog.cancel() }

        async let out = Self.drain(outPipe.fileHandleForReading)
        async let err = Self.drain(errPipe.fileHandleForReading)
        var status: Int32 = -1
        for await s in exits { status = s }
        let output = ProcessOutput(status: status, stdout: await out, stderr: await err)
        if box.wasTerminatedByWatchdog {
            throw ProcessRunnerError.timedOut(executable: executable.lastPathComponent)
        }
        return output
    }

    /// 以 readabilityHandler 讀到 EOF。
    /// 不用 `FileHandle.bytes`：實測同時讀 stdout 與 stderr 兩個 pipe 時，一邊的阻塞讀取會卡住另一邊，
    /// 子程序寫滿 pipe 緩衝區後就無法結束。
    private static func drain(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            let buffer = DrainBuffer()
            handle.readabilityHandler = { h in
                let chunk = h.availableData
                if chunk.isEmpty {
                    h.readabilityHandler = nil
                    if let data = buffer.finish() { continuation.resume(returning: data) }
                } else {
                    buffer.append(chunk)
                }
            }
        }
    }
}

/// readabilityHandler 在 Foundation 的背景執行緒呼叫，以 NSLock 保護
private final class DrainBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var finished = false

    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }

    /// 只有第一次呼叫會回傳資料，避免 continuation 被 resume 兩次
    func finish() -> Data? {
        lock.withLock {
            guard !finished else { return nil }
            finished = true
            return data
        }
    }
}

/// `Process` 不是 Sendable；watchdog 只會呼叫 terminate()，由 NSLock 保護狀態
private final class ProcessBox: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var terminated = false

    init(_ process: Process) { self.process = process }

    func terminate() {
        lock.withLock {
            guard process.isRunning else { return }
            terminated = true
            process.terminate()
        }
    }

    var wasTerminatedByWatchdog: Bool { lock.withLock { terminated } }
}
