import Foundation
import RemoteKitSSH
import Synchronization

/// 每個測試獨立的暫存資料夾（不使用真實 ~/.ssh）
struct TempDir: ~Copyable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ relative: String, _ text: String) throws -> URL {
        let file = url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
}

/// 記錄呼叫並回傳預設結果的 ProcessRunner
final class StubRunner: ProcessRunner {
    struct Call: Sendable, Equatable { let executable: String; let arguments: [String] }
    let calls = Mutex<[Call]>([])
    let handler: @Sendable (Call) -> ProcessOutput

    init(handler: @escaping @Sendable (Call) -> ProcessOutput) { self.handler = handler }

    func run(_ executable: URL, arguments: [String], timeout: Duration) async throws -> ProcessOutput {
        let call = Call(executable: executable.path, arguments: arguments)
        calls.withLock { $0.append(call) }
        return handler(call)
    }
}

extension ProcessOutput {
    static func ok(_ stdout: String) -> ProcessOutput {
        ProcessOutput(status: 0, stdout: Data(stdout.utf8), stderr: Data())
    }
}
