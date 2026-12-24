import Foundation
import RemoteKitCore
import RemoteKitSession
import RemoteKitTransfer
import Testing

@Suite("上傳 × Docker sshd", .enabled(if: integrationEnabled))
struct UploadIntegrationTests {
    @Test(arguments: [false, true]) func skipKeepBothAndReplace(maximumLength: Bool) async throws {
        let temp = try TempDir()
        let session = makeManager(temp.url).session(for: DockerFixture.alias)
        await session.connect()
        let engine = TransferEngine()
        let directory = home.appending([name("upload"), name("rf-\(UUID().uuidString)")])
        try await session.withTransport { try await $0.makeDirectory(directory) }
        let stem = maximumLength ? String(repeating: "界", count: 82) : "project"
        let filename = maximumLength ? stem + "ab.tar.gz" : stem + ".tar.gz"
        let local = temp.url.appending(path: filename)
        let target = directory.appending(name(filename))
        let copy = directory.appending(name(stem + " 2.tar.gz"))
        func upload(_ content: String, resolve: UploadConflict.Resolution) async throws -> TransferRecord {
            try Data(content.utf8).write(to: local)
            let id = try await engine.upload(local, to: directory, alias: DockerFixture.alias, session: session) { _ in resolve }
            return try #require(await engine.waitUntilFinished(id))
        }
        #expect(try await upload("original", resolve: .skip).state == .completed)
        #expect(try await upload("skip this", resolve: .skip).skipped == [filename])
        #expect(try await upload("saved separately", resolve: .keepBoth).uploadDestination == copy)
        let replacement = try await upload("replacement", resolve: .replace)
        #expect(replacement.state == .completed)
        #expect(replacement.warning == nil)
        let (originalContents, copyContents, entries) = try await session.withTransport {
            let original = try await $0.read(target, offset: 0, length: 128)
            let second = try await $0.read(copy, offset: 0, length: 128)
            let entries = try await $0.listDirectory(directory)
            try await $0.removeFile(target)
            try await $0.removeFile(copy)
            try await $0.removeDirectory(directory)
            return (original, second, entries)
        }
        #expect(originalContents == Data("replacement".utf8))
        #expect(copyContents == Data("saved separately".utf8))
        #expect(entries.count == 2)
        await session.disconnect()
    }
}
