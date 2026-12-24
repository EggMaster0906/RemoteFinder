import Foundation
import RemoteKitCore
import RemoteKitSSH
import Testing

/// `RUN_INTEGRATION=1` 才執行；需先 `docker/setup.sh` 與 `docker compose -f docker/compose.yaml up -d --build`
let integrationEnabled = ProcessInfo.processInfo.environment["RUN_INTEGRATION"] == "1"

enum DockerFixture {
    static let alias = "remotefinder-docker"

    /// RemoteFinder/（本檔位於 Packages/RemoteKit/Tests/IntegrationTests/）
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// 測試專用 ssh_config（docker/setup.sh 產生），其 UserKnownHostsFile 指向 docker/keys/known_hosts
    static var sshConfig: URL { repoRoot.appendingPathComponent("docker/keys/ssh_config") }

    static func catalog() -> HostCatalog { HostCatalog.explicit(configFile: sshConfig) }

    static func profile() async throws -> HostProfile { try await catalog().resolve(alias) }

    /// App 信任清單放在暫存位置，走真實的 HostKeyVerifier 路徑（不使用 acceptAnything）
    static func verifier(_ dir: URL) -> HostKeyVerifier {
        HostKeyVerifier(appTrustStore: dir.appendingPathComponent("app_known_hosts"), homeDirectory: dir)
    }

    static func connected(configuration: CitadelTransport.Configuration = .init()) async throws -> (CitadelTransport, TempDir) {
        let dir = try TempDir()
        let transport = CitadelTransport(configuration: configuration)
        try await transport.connect(try await profile(), verifier: verifier(dir.url))
        return (transport, dir)
    }
}

final class TempDir: Sendable {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteKitIT-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

func name(_ s: String) -> RemoteName { RemoteName(s)! }

let home = RemotePath.root(.posix).appending([name("home"), name("tester")])
let edgeCases = RemotePath.root(.posix).appending([name("opt"), name("edge-cases")])
let maximumLengthName = String(repeating: "0", count: 251) + ".txt"
