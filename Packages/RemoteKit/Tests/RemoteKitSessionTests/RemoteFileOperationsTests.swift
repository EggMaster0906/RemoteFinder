import Foundation
import RemoteKitCore
import RemoteKitSSH
import Testing
@testable import RemoteKitSession

@Suite("遠端檔案操作")
struct RemoteFileOperationsTests {
    @Test(arguments: ["", ".", "..", "a/b", "a\u{0}b", "a\u{FFFD}b"])
    func invalidFileNames(_ input: String) {
        #expect(throws: RemoteFileOperationError.invalidName(input)) {
            try RemoteFileOperations.name(input, on: .posix)
        }
    }

    @Test(arguments: ["a\\b", "file:stream", "a.", "a ", "con.txt", "LPT².txt", "x*", "x\ny"])
    func invalidWindowsFileNames(_ input: String) {
        #expect(throws: RemoteFileOperationError.invalidName(input)) {
            try RemoteFileOperations.name(input, on: .windows)
        }
    }

    @Test func renameCaseOnlyOnWindowsRestoresOldNameOnFailure() async throws {
        let transport = MockTransport(home: windowsHome)
        let source = makeItem("Report.txt", .file, in: windowsHome)
        let newName = try #require(RemoteName("report.txt"))
        let target = windowsHome.appending(newName)
        await transport.setListing(windowsHome, .success([.item(source)]))
        await transport.rejectRename(to: target)

        await #expect(throws: TransportError.permissionDenied(target.displayString)) {
            try await RemoteFileOperations.rename(source, to: newName, using: transport)
        }
        let writes = await transport.writes
        try #require(writes.count == 5)
        guard case let .create(staging) = try #require(writes.first),
              case let .rename(from, temporary) = writes[1] else {
            Issue.record("應先建立暫存資料夾，再搬移原始檔案")
            return
        }
        #expect(from == source.path)
        #expect(temporary.parent == staging)
        #expect(Array(writes.suffix(3)) == [.rename(temporary, target), .rename(temporary, source.path), .rmdir(staging)])
    }

    @Test func caseOnlyRenameMakesTwoMovesOnWindows() async throws {
        let transport = MockTransport(home: windowsHome)
        let source = makeItem("Report.txt", .file, in: windowsHome)
        let newName = try #require(RemoteName("report.txt"))
        await transport.setListing(windowsHome, .success([.item(source)]))
        try await RemoteFileOperations.rename(source, to: newName, using: transport)
        let writes = await transport.writes
        try #require(writes.count == 4)
        guard case let .rename(from, temporary) = writes[1] else {
            Issue.record("應先搬移到暫存位置")
            return
        }
        #expect(from == source.path)
        #expect(writes[2] == .rename(temporary, windowsHome.appending(newName)))
    }

    @Test func preflightRejectsUnavailableNameBeforeAnyDeletion() async throws {
        let transport = MockTransport(home: posixHome)
        let folder = makeItem("docs", .directory, in: posixHome)
        await transport.setListing(folder.path, .success([.item(makeItem("valid", .file, in: folder.path)),
                                                         .nameUnavailable(displayName: "x\u{FFFD}")]))
        await #expect(throws: RemoteFileOperationError.unreadableName(folder.path.displayString)) {
            try await RemoteFileOperations.deletionPlan(for: folder, using: transport)
        }
        #expect(await transport.writes.isEmpty)
    }

    @Test func deletionUnlinksSymbolicLinksAndRemovesChildrenFirst() async throws {
        let transport = MockTransport(home: posixHome)
        let folder = makeItem("docs", .directory, in: posixHome)
        let child = makeItem("sub", .directory, in: folder.path)
        let link = makeItem("jump", .symlink, in: child.path)
        await transport.setListing(folder.path, .success([.item(child)]))
        await transport.setListing(child.path, .success([.item(link)]))
        let plan = try await RemoteFileOperations.deletionPlan(for: folder, using: transport)
        try await RemoteFileOperations.remove(plan, using: transport)
        #expect(await transport.listedPaths == [folder.path, child.path])
        #expect(await transport.writes == [.unlink(link.path), .rmdir(child.path), .rmdir(folder.path)])
    }

    @Test func deletionStopsIfParentWasReplacedByLink() async throws {
        let transport = MockTransport(home: posixHome)
        let folder = makeItem("docs", .directory, in: posixHome)
        let file = makeItem("data", .file, in: folder.path)
        let outside = posixHome.appending(try #require(RemoteName("outside")))
        await transport.setListing(folder.path, .success([.item(file)]))
        let plan = try await RemoteFileOperations.deletionPlan(for: folder, using: transport)
        await transport.setRealpath(folder.path, to: outside)
        await #expect(throws: RemoteFileOperationError.changed(folder.path.displayString)) {
            try await RemoteFileOperations.remove(plan, using: transport)
        }
        #expect(await transport.writes.isEmpty)
    }

    private func makeItem(_ name: String, _ kind: RemoteItem.Kind, in parent: RemotePath) -> RemoteItem {
        RemoteItem(path: parent.appending(RemoteName(name)!), kind: kind, size: nil, modified: nil, permissions: nil)
    }
}
