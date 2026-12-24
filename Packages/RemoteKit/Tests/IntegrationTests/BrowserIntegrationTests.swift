import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

/// 以真實 SFTP 驗證 Phase 2 的瀏覽流程（F3、F4、F11）與大目錄效能
@MainActor
@Suite("BrowserModel × Docker sshd", .enabled(if: integrationEnabled), .serialized)
struct BrowserIntegrationTests {
    func waitUntil(timeout: Duration = .seconds(15), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func connectedBrowser(_ dir: TempDir) async throws -> (BrowserModel, HostSession) {
        let manager = makeManager(dir.url)
        let session = manager.session(for: DockerFixture.alias)
        let browser = BrowserModel(alias: DockerFixture.alias, session: session)
        // 首次連線：信任測試 sshd 的 host key 已在 docker/keys/known_hosts，不需確認
        browser.connect()
        #expect(await waitUntil { browser.currentPath == home && !browser.isLoading })
        return (browser, session)
    }

    @Test func browseHomeDataAndSymlink() async throws {
        let dir = try TempDir()
        let (browser, session) = try await connectedBrowser(dir)
        #expect(browser.platform == .posix)
        #expect(browser.rows.map(\.displayName) == ["data", "upload", "data-link"])

        // 進入 data：非 UTF-8 檔名顯示但停用
        let data = try #require(browser.rows.first { $0.displayName == "data" })
        browser.open(data)
        #expect(await waitUntil { browser.currentPath == home.appending(name("data")) && !browser.isLoading })
        #expect(browser.rows.contains { !$0.isEnabled })
        #expect(browser.rows.contains { $0.displayName == "hello.md" && $0.item?.permissionString == "-rw-r--r--" })

        // 上一層後選取 data；symlink 指向資料夾可進入
        browser.goUp()
        #expect(await waitUntil { browser.currentPath == home && !browser.isLoading })
        #expect(browser.selectedRows.map(\.displayName) == ["data"])
        let link = try #require(browser.rows.first { $0.displayName == "data-link" })
        #expect(link.item?.kind == .symlink)
        #expect(browser.open(link))
        #expect(await waitUntil { browser.currentPath == home.appending(name("data-link")) && !browser.isLoading })
        #expect(browser.rows.contains { $0.displayName == "hello.md" })

        // 權限不足與不存在：非阻斷提示，位置不變
        try browser.go(toUserInput: "/root")
        #expect(await waitUntil { browser.banner != nil && !browser.isLoading })
        #expect(browser.currentPath == home.appending(name("data-link")))
        #expect(browser.sessionState.isConnected)
        browser.dismissBanner()
        try browser.go(toUserInput: "/nope/missing")
        #expect(await waitUntil { browser.banner != nil && !browser.isLoading })
        #expect(browser.banner?.message.contains("/nope/missing") == true)

        try browser.go(toUserInput: "~")
        #expect(await waitUntil { browser.currentPath == home && !browser.isLoading })
        await session.disconnect()
    }

    @Test func createRenameAndDeleteFolderTree() async throws {
        let temp = try TempDir()
        let (browser, session) = try await connectedBrowser(temp)
        let uploads = home.appending(name("upload"))
        browser.open(uploads)
        #expect(await waitUntil { browser.currentPath == uploads && !browser.isLoading })
        let folderName = "檔案操作-\(UUID().uuidString)"
        let initial = uploads.appending(name(folderName))
        await browser.makeDirectory(named: folderName, in: uploads)
        #expect(await waitUntil { !browser.isLoading })
        let folder = try #require(browser.selectedRows.first?.item)
        #expect(folder.path == initial)

        let renamedName = folderName + " '最新版'"
        let renamedPath = uploads.appending(name(renamedName))
        await browser.rename(folder, to: renamedName, in: uploads)
        #expect(await waitUntil { !browser.isLoading })
        #expect(browser.selectedRows.first?.item?.path == renamedPath)
        #expect(!browser.rows.contains { $0.item?.path == initial })

        let nested = renamedPath.appending(name("子目錄"))
        let source = temp.url.appending(path: "data.txt")
        try Data("phase 5".utf8).write(to: source)
        try await session.withTransport {
            try await $0.makeDirectory(nested)
            try await $0.upload(source, to: nested.appending(name("file.txt")), progress: { _ in })
        }
        browser.refresh()
        #expect(await waitUntil { !browser.isLoading })
        let renamed = try #require(browser.rows.first { $0.item?.path == renamedPath }?.item)
        await browser.deleteConfirmed([renamed], in: uploads)
        #expect(await waitUntil { !browser.isLoading })
        #expect(browser.banner == nil)
        #expect(!browser.rows.contains { $0.item?.path == renamedPath })
        await session.disconnect()
    }

    @Test func browseEdgeCases() async throws {
        let dir = try TempDir()
        let (browser, session) = try await connectedBrowser(dir)
        browser.open(edgeCases)
        try #require(await waitUntil { browser.currentPath == edgeCases && !browser.isLoading })

        let unavailable = browser.rows.filter { !$0.isEnabled }
        #expect(unavailable.count == 3)
        #expect(Set(unavailable.map(\.id)).count == 3)
        #expect(unavailable.allSatisfy { $0.displayName == "bad-�.txt" && !browser.open($0) })
        let longName = try #require(browser.rows.first { $0.displayName == maximumLengthName })
        #expect(longName.item?.name?.raw == Data(maximumLengthName.utf8))

        for filename in ["denied", "broken-link", "loop-link"] {
            browser.dismissBanner()
            let row = try #require(browser.rows.first { $0.displayName == filename })
            #expect(browser.open(row))
            #expect(await waitUntil { browser.banner != nil && !browser.isLoading })
            #expect(browser.banner?.message.contains(filename) == true)
            #expect(browser.currentPath == edgeCases)
            #expect(browser.sessionState.isConnected)
        }

        let empty = edgeCases.appending(name("empty"))
        browser.open(empty)
        #expect(await waitUntil { browser.currentPath == empty && !browser.isLoading })
        #expect(browser.rows.isEmpty && browser.totalCount == 0)
        #expect(browser.selection.isEmpty)
        #expect(browser.banner == nil)
        browser.goUp()
        #expect(await waitUntil { browser.currentPath == edgeCases && !browser.isLoading })
        #expect(browser.selectedRows.map(\.displayName) == ["empty"])
        await session.disconnect()
    }

    @Test func tenThousandEntries() async throws {
        let dir = try TempDir()
        let (browser, session) = try await connectedBrowser(dir)
        let many = try RemotePath(sftpString: "/opt/many", platform: .posix)

        let start = ContinuousClock.now
        browser.open(many)
        #expect(await waitUntil(timeout: .seconds(30)) { browser.currentPath == many && !browser.isLoading })
        let listed = ContinuousClock.now - start
        #expect(browser.rows.count == 10_000)
        #expect(browser.rows.prefix(3).map(\.displayName) == ["file-1.txt", "file-2.txt", "file-3.txt"])
        #expect(browser.rows.last?.displayName == "file-10000.txt")

        // 換欄位排序（主執行緒上同步完成）
        let sortStart = ContinuousClock.now
        browser.sortOrder = BrowserSortOrder(.name, ascending: false)
        let sorted = ContinuousClock.now - sortStart
        #expect(browser.rows.first?.displayName == "file-10000.txt")
        print("10,000 筆：列出（含排序）\(listed)，重新排序 \(sorted)")
        #expect(sorted < .milliseconds(500))
        let permissionSortStart = ContinuousClock.now
        browser.sortOrder = BrowserSortOrder(.permissions)
        let permissionSorted = ContinuousClock.now - permissionSortStart
        #expect(browser.rows.count == 10_000)
        #expect(browser.rows.first?.displayName == "file-1.txt")
        print("10,000 筆：依權限排序 \(permissionSorted)")
        #expect(permissionSorted < .milliseconds(500))
        await session.disconnect()
    }
}
