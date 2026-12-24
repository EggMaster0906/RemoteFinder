import Foundation
import RemoteKitCore
import RemoteKitSession
import Testing
@testable import RemoteKitTransfer

@Suite("上傳佇列")
struct UploadTests {
    private func start(_ local: URL, harness h: TransferHarness,
                       conflict: @escaping @Sendable (UploadConflict) async throws -> UploadConflict.Resolution) async throws -> TransferID {
        try await h.engine.upload(local, to: h.transport.home, alias: "test-host", session: h.session,
                                  resolveConflict: conflict)
    }

    @Test func folderIsPublishedOnlyWhenComplete() async throws {
        let h = await TransferHarness()
        defer { try? FileManager.default.removeItem(at: h.downloads) }
        let folder = h.downloads.appending(path: "report", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder.appending(path: "empty"), withIntermediateDirectories: true)
        try Data("內容".utf8).write(to: folder.appending(path: "a.txt"))
        await h.transport.holdUploads()
        let id = try await start(folder, harness: h) { _ in
            Issue.record("首次上傳不應要求選擇")
            return .skip
        }
        #expect(await waitUntil { await h.transport.waitingUploads == 1 })
        let foldersDuringUpload = await h.transport.directories
        #expect(!foldersDuringUpload.contains(h.path("/home/u/report")))
        await h.transport.releaseUploads()
        let record = await h.finished(id)
        #expect(record.state == .completed)
        #expect(record.transferredBytes == 6)
        #expect(record.uploadDestination == h.path("/home/u/report"))
        let directories = await h.transport.directories
        #expect(directories == [h.path("/home/u/report"), h.path("/home/u/report/empty")])
        let uploaded = await h.transport.files[h.path("/home/u/report/a.txt")]
        #expect(uploaded?.data == Data("內容".utf8))
    }

    @Test func detectsDanglingLinkAsCollisionAndPreservesItOnSkip() async throws {
        let h = await TransferHarness()
        defer { try? FileManager.default.removeItem(at: h.downloads) }
        let local = h.downloads.appending(path: "link")
        try Data().write(to: local)
        let link = h.path("/home/u/link")
        let missing = h.path("/home/u/missing")
        await h.transport.addSymlink(link, to: missing)
        let id = try await start(local, harness: h) { conflict in
            #expect(conflict.existing.kind == .symlink)
            return .skip
        }
        let record = await h.finished(id)
        #expect(record.state == .completed)
        #expect(record.skipped == ["link"])
        #expect(await h.transport.symlinks[link] == missing)
        #expect(await h.transport.directories.isEmpty)
    }

    @Test func cancellationRemovesStagingAndRetryStartsOver() async throws {
        let h = await TransferHarness()
        defer { try? FileManager.default.removeItem(at: h.downloads) }
        let local = h.downloads.appending(path: "new.txt")
        try Data("complete".utf8).write(to: local)
        await h.transport.holdUploads()
        let id = try await start(local, harness: h) { _ in .skip }
        #expect(await waitUntil { await h.transport.waitingUploads == 1 })
        await h.engine.cancel(id)
        #expect(await h.finished(id).state == .cancelled)
        #expect(await h.transport.directories.isEmpty)
        #expect(await h.transport.files.isEmpty)
        await h.engine.retry(id)
        let record = await h.finished(id)
        #expect(record.state == .completed)
        #expect(record.attempt == 2)
        #expect(await h.transport.files[h.path("/home/u/new.txt")]?.data == Data("complete".utf8))
    }

    @Test func failedReplacementRestoresOriginal() async throws {
        let h = await TransferHarness()
        defer { try? FileManager.default.removeItem(at: h.downloads) }
        let local = h.downloads.appending(path: "a.txt")
        try Data("new".utf8).write(to: local)
        let target = h.path("/home/u/a.txt")
        await h.transport.put(target, "old")
        await h.transport.rejectPublishing()
        let id = try await start(local, harness: h) { _ in .replace }
        #expect(await h.finished(id).state.isRetryable)
        #expect(await h.transport.directories.isEmpty)
        #expect(await h.transport.files[target]?.data == Data("old".utf8))
    }

    @Test func localSymbolicLinkIsRejectedBeforeCreatingRemoteStaging() async throws {
        let h = await TransferHarness()
        defer { try? FileManager.default.removeItem(at: h.downloads) }
        let local = h.downloads.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: h.downloads.appending(path: "target"))
        let id = try await start(local, harness: h) { _ in .skip }
        #expect(await h.finished(id).state.isRetryable)
        #expect(await h.transport.directories.isEmpty)
    }
}
