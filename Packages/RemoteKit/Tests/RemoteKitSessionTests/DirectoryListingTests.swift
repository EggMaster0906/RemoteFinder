import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSession

func entry(_ name: String, _ kind: RemoteItem.Kind, size: UInt64? = nil, modified: TimeInterval? = nil,
           mode: UInt32? = nil, in dir: RemotePath = posixHome) -> RemoteDirectoryEntry {
    .item(RemoteItem(path: dir.appending(RemoteName(name)!), kind: kind, size: size,
                     modified: modified.map { Date(timeIntervalSince1970: $0) }, permissions: mode))
}

@Suite("DirectoryListing 排序與過濾")
struct DirectoryListingTests {
    let rows = DirectoryListing.rows(from: [
        entry("b.txt", .file, size: 10, modified: 300),
        entry("Docs", .directory, modified: 100),
        entry(".hidden", .file, size: 1, modified: 50),
        entry("a10.md", .file, size: 500, modified: 200),
        entry("a2.md", .file, size: nil, modified: nil),
        entry(".config", .directory),
        entry("link", .symlink, size: 7),
        .nameUnavailable(displayName: "\u{FFFD}\u{FFFD}.txt"),
    ])

    func names(_ sort: BrowserSortOrder, hidden: Bool = true) -> [String] {
        DirectoryListing.arrange(rows, sort: sort, showHidden: hidden).map(\.displayName)
    }

    @Test func foldersFirstThenNaturalNameOrder() {
        #expect(names(.init(.name)) == [".config", "Docs", ".hidden", "a2.md", "a10.md", "b.txt", "link", "\u{FFFD}\u{FFFD}.txt"])
    }

    @Test func descendingKeepsFoldersOnTop() {
        #expect(names(.init(.name, ascending: false)).prefix(2) == ["Docs", ".config"])
        #expect(names(.init(.name, ascending: false)).last == ".hidden")
    }

    @Test func hiddenFilesAreFiltered() {
        #expect(names(.init(.name), hidden: false) == ["Docs", "a2.md", "a10.md", "b.txt", "link", "\u{FFFD}\u{FFFD}.txt"])
    }

    @Test func sizeSortPutsMissingValuesLast() {
        let files = names(.init(.size)).filter { !["Docs", ".config"].contains($0) }
        #expect(files == [".hidden", "link", "b.txt", "a10.md", "a2.md", "\u{FFFD}\u{FFFD}.txt"])
    }

    @Test func modifiedSortDescending() {
        let files = names(.init(.modified, ascending: false)).filter { !["Docs", ".config"].contains($0) }
        #expect(files.prefix(3) == ["b.txt", "a10.md", ".hidden"])
    }

    @Test func kindSortGroupsByExtension() {
        let files = names(.init(.kind)).filter { !["Docs", ".config"].contains($0) }
        // 無副檔名（.hidden、link）在前，接著 md、txt
        #expect(files == [".hidden", "link", "a2.md", "a10.md", "b.txt", "\u{FFFD}\u{FFFD}.txt"])
    }

    @Test func unavailableRowsAreDisabledAndDistinct() {
        let unavailable = DirectoryListing.rows(from: [.nameUnavailable(displayName: "x"), .nameUnavailable(displayName: "x")])
        #expect(unavailable.map(\.isEnabled) == [false, false])
        #expect(Set(unavailable.map(\.id)).count == 2)
    }

    @Test func nfcAndNfdNamesStayDistinctAndStable() {
        let nfc = "caf\u{E9}", nfd = "cafe\u{301}"
        let r = DirectoryListing.rows(from: [entry(nfd, .file), entry(nfc, .file)])
        let a = DirectoryListing.arrange(r, sort: .default, showHidden: true)
        let b = DirectoryListing.arrange(r.reversed(), sort: .default, showHidden: true)
        #expect(a.map(\.id) == b.map(\.id))
        #expect(Set(a.map(\.id)).count == 2)
    }

    @Test func fileExtension() {
        #expect(BrowserRow(item: RemoteItem(path: posixHome.appending(RemoteName("A.TAR.GZ")!), kind: .file,
                                            size: nil, modified: nil, permissions: nil)).fileExtension == "gz")
        #expect(BrowserRow(item: RemoteItem(path: posixHome.appending(RemoteName(".bashrc")!), kind: .file,
                                            size: nil, modified: nil, permissions: nil)).fileExtension == "")
        #expect(BrowserRow(item: RemoteItem(path: posixHome.appending(RemoteName("v1.2")!), kind: .directory,
                                            size: nil, modified: nil, permissions: nil)).fileExtension == "")
    }
}

@Suite("權限字串")
struct PermissionStringTests {
    func perm(_ kind: RemoteItem.Kind, _ mode: UInt32?) -> String? {
        RemoteItem(path: posixHome, kind: kind, size: nil, modified: nil, permissions: mode).permissionString
    }

    @Test func common() {
        #expect(perm(.directory, 0o040755) == "drwxr-xr-x")
        #expect(perm(.file, 0o100644) == "-rw-r--r--")
        #expect(perm(.symlink, 0o120777) == "lrwxrwxrwx")
        #expect(perm(.file, nil) == nil)
    }

    @Test func specialBits() {
        #expect(perm(.file, 0o104755) == "-rwsr-xr-x")
        #expect(perm(.directory, 0o041777) == "drwxrwxrwt")
        #expect(perm(.file, 0o102644) == "-rw-r-Sr--")
    }
}

@Suite("NavigationHistory")
struct NavigationHistoryTests {
    let a = try! RemotePath(sftpString: "/a", platform: .posix)
    let b = try! RemotePath(sftpString: "/b", platform: .posix)
    let c = try! RemotePath(sftpString: "/c", platform: .posix)

    @Test func backAndForward() {
        var h = NavigationHistory()
        h.visit(a); h.visit(b); h.visit(c)
        #expect(h.goBack() == b)
        #expect(h.goBack() == a)
        #expect(h.goBack() == nil)
        #expect(h.goForward() == b)
        #expect(h.current == b)
        #expect(h.canGoBack && h.canGoForward)
    }

    @Test func visitClearsForwardAndIgnoresSamePath() {
        var h = NavigationHistory()
        h.visit(a); h.visit(b)
        _ = h.goBack()
        h.visit(a)
        #expect(h.canGoForward)
        h.visit(c)
        #expect(!h.canGoForward)
        #expect(h.backStack == [a])
    }
}
