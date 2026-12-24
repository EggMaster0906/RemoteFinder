import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession
@testable import RemoteKitTransfer

/// 以真實 SFTP 驗證 Phase 3 的預覽快取（F6–F8）
@Suite("PreviewLoader × Docker sshd", .enabled(if: integrationEnabled), .serialized)
struct PreviewIntegrationTests {
    func connectedSession(_ dir: TempDir) async throws -> HostSession {
        let session = makeManager(dir.url).session(for: DockerFixture.alias)
        await session.connect()
        #expect(await session.state.isConnected)
        return session
    }

    func inode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.intValue
    }

    @Test func cachesUntilRemoteChanges() async throws {
        let dir = try TempDir()
        let session = try await connectedSession(dir)
        let loader = PreviewLoader(cache: PreviewCache(root: dir.url.appending(path: "cache")))

        // 既有檔案：保留檔名與副檔名、唯讀
        let hello = home.appending([name("data"), name("hello.md")])
        let first = try await loader.localCopy(of: hello, alias: DockerFixture.alias, session: session)
        #expect(first.lastPathComponent == "hello.md")
        #expect(try String(contentsOf: first, encoding: .utf8).contains("hello from docker sshd"))
        #expect(!FileManager.default.isWritableFile(atPath: first.path))

        // 未變更：同一個檔案（沒有重新下載），而且很快
        let clock = ContinuousClock()
        var again = first
        let elapsed = try await clock.measure {
            again = try await loader.localCopy(of: hello, alias: DockerFixture.alias, session: session)
        }
        #expect(again == first)
        #expect(try inode(again) == inode(first))
        #expect(elapsed < .seconds(1))

        // 遠端修改後取得新版
        let work = home.appending([name("upload"), name("preview-\(UUID().uuidString)")])
        let remote = work.appending(name("note.txt"))
        let local = dir.url.appending(path: "note.txt")
        try await session.withTransport { try await $0.makeDirectory(work) }
        try Data("version one".utf8).write(to: local)
        try await session.withTransport { try await $0.upload(local, to: remote, progress: { _ in }) }
        let v1 = try await loader.localCopy(of: remote, alias: DockerFixture.alias, session: session)
        #expect(try String(contentsOf: v1, encoding: .utf8) == "version one")

        try Data("version two!".utf8).write(to: local)
        try await session.withTransport { try await $0.upload(local, to: remote, progress: { _ in }) }
        let v2 = try await loader.localCopy(of: remote, alias: DockerFixture.alias, session: session)
        #expect(v2 == v1)
        #expect(try String(contentsOf: v2, encoding: .utf8) == "version two!")

        // 資料夾不能預覽
        await #expect(throws: PreviewError.self) {
            try await loader.localCopy(of: work, alias: DockerFixture.alias, session: session)
        }

        try await session.withTransport { try await $0.removeFile(remote) }
        try await session.withTransport { try await $0.removeDirectory(work) }
        await session.disconnect()
    }

    @Test func symlinkToFileIsPreviewed() async throws {
        let dir = try TempDir()
        let session = try await connectedSession(dir)
        let loader = PreviewLoader(cache: PreviewCache(root: dir.url.appending(path: "cache")))
        // data-link 指向 data 資料夾：經由它取得的檔案與原檔內容相同
        let viaLink = home.appending([name("data-link"), name("hello.md")])
        let url = try await loader.localCopy(of: viaLink, alias: DockerFixture.alias, session: session)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("hello from docker sshd"))
        await session.disconnect()
    }
}
