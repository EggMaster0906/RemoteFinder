import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

@MainActor
@Suite("BrowserModel 瀏覽狀態")
struct BrowserModelTests {
    let docs = posixHome.appending(RemoteName("Docs")!)

    func makeBrowser(home: RemotePath = posixHome) async -> (BrowserModel, Harness) {
        let h = Harness(home: home, keepalive: .seconds(60))
        await h.transport.setListing(home, .success([entry("Docs", .directory, in: home), entry("a.txt", .file, in: home),
                                                     entry(".env", .file, in: home), entry("link", .symlink, in: home)]))
        let browser = BrowserModel(alias: "test-host", session: h.session)
        return (browser, h)
    }

    func connected(_ browser: BrowserModel) async -> Bool {
        browser.connect()
        return await eventually { await MainActor.run { browser.currentPath != nil && !browser.isLoading } }
    }

    @Test func connectListsHomeWithHiddenFilesFiltered() async throws {
        let (browser, h) = await makeBrowser()
        #expect(await connected(browser))
        #expect(browser.currentPath == posixHome)
        #expect(browser.platform == .posix)
        #expect(browser.rows.map(\.displayName) == ["Docs", "a.txt", "link"])
        #expect(browser.totalCount == 4)
        browser.showHidden = true
        #expect(browser.rows.map(\.displayName) == ["Docs", ".env", "a.txt", "link"])
        browser.selection = [browser.rows[1].id]
        browser.showHidden = false
        #expect(browser.selection.isEmpty)
        #expect(!browser.canGoBack)
        #expect(browser.breadcrumbs.map(\.displayString) == ["/", "/home", "/home/u"])
        await h.session.disconnect()
    }

    @Test func releasedBrowserStopsObservingAndReleasesSession() async {
        let transport: MockTransport
        do {
            let (browser, harness) = await makeBrowser()
            transport = harness.transport
            #expect(await connected(browser))
        }
        #expect(await eventually { await transport.disconnectCount == 1 })
    }

    @Test func openBackForwardUp() async throws {
        let (browser, h) = await makeBrowser()
        await h.transport.setListing(docs, .success([entry("x.md", .file, in: docs)]))
        #expect(await connected(browser))

        browser.open(browser.rows[0])
        #expect(await eventually { await MainActor.run { browser.currentPath == docs } })
        #expect(browser.rows.map(\.displayName) == ["x.md"])
        #expect(browser.canGoBack)

        browser.goBack()
        #expect(await eventually { await MainActor.run { browser.currentPath == posixHome } })
        #expect(browser.canGoForward)

        browser.goForward()
        #expect(await eventually { await MainActor.run { browser.currentPath == docs } })

        browser.goUp()
        #expect(await eventually { await MainActor.run { browser.currentPath == posixHome } })
        #expect(!browser.canGoForward)
        // 回到上層時選取剛才的子資料夾
        #expect(browser.selection == [.path(docs)])
        #expect(browser.selectedRows.map(\.displayName) == ["Docs"])
        await h.session.disconnect()
    }

    @Test func failedNavigationKeepsCurrentFolderAndShowsBanner() async throws {
        let (browser, h) = await makeBrowser()
        let secret = try RemotePath(sftpString: "/root", platform: .posix)
        await h.transport.setListing(secret, .failure(TransportError.permissionDenied("/root")))
        #expect(await connected(browser))

        browser.open(secret)
        #expect(await eventually { await MainActor.run { browser.banner != nil && !browser.isLoading } })
        #expect(browser.banner?.kind == .error)
        #expect(browser.banner?.message == "沒有權限：/root")
        #expect(browser.currentPath == posixHome)
        #expect(!browser.canGoBack)
        #expect(browser.sessionState.isConnected)
        browser.dismissBanner()
        #expect(browser.banner == nil)
        await h.session.disconnect()
    }

    @Test func symlinkToDirectoryIsOpened() async throws {
        let (browser, h) = await makeBrowser()
        #expect(await connected(browser))
        let link = try #require(browser.rows.first { $0.displayName == "link" })
        #expect(browser.open(link))
        #expect(await eventually { await MainActor.run { browser.currentPath == link.item?.path } })
        await h.session.disconnect()
    }

    @Test func delayedSymlinkDoesNotOverrideLaterNavigation() async throws {
        let (browser, h) = await makeBrowser()
        #expect(await connected(browser))
        let link = try #require(browser.rows.first { $0.displayName == "link" })
        await h.transport.holdStat(try #require(link.item?.path))
        #expect(browser.open(link))
        let opening = try #require(browser.linkOpenTask)
        #expect(await eventually { await h.transport.isStatWaiting })
        browser.open(docs)
        await h.transport.releaseStat()
        await opening.value
        #expect(await eventually { await MainActor.run { browser.currentPath == docs && !browser.isLoading } })
        #expect(browser.banner == nil)
        await h.session.disconnect()
    }

    @Test func filesGoToOpenFileHandler() async throws {
        let (browser, h) = await makeBrowser()
        #expect(await connected(browser))
        let file = try #require(browser.rows.first { $0.displayName == "a.txt" })
        // 沒有處理者時不處理（App 會發出提示音）
        #expect(!browser.open(file))
        var opened: [BrowserRow] = []
        browser.onOpenFile = { opened.append($0) }
        #expect(browser.open(file))
        #expect(opened == [file])
        #expect(browser.currentPath == posixHome)
        await h.session.disconnect()
    }

    @Test func goToUserInput() async throws {
        let (browser, h) = await makeBrowser()
        #expect(await connected(browser))
        #expect(throws: RemotePathError.self) { try browser.go(toUserInput: "relative/path") }
        try browser.go(toUserInput: "/home/u/Docs/")
        #expect(await eventually { await MainActor.run { browser.currentPath == docs } })
        try browser.go(toUserInput: "~")
        #expect(await eventually { await MainActor.run { browser.currentPath == posixHome } })
        await h.session.disconnect()
    }

    @Test func windowsDrivesAndSwitching() async throws {
        let (browser, h) = await makeBrowser(home: windowsHome)
        await h.transport.setListing(.root(.windows), .success([
            entry("C:", .directory, in: .root(.windows)), entry("E:", .directory, in: .root(.windows)),
        ]))
        #expect(await connected(browser))
        #expect(browser.platform == .windows)
        #expect(await eventually { await MainActor.run { browser.drives.map(\.display) == ["C:", "E:"] } })
        #expect(browser.currentDrive?.display == "C:")
        #expect(browser.breadcrumbs.map(\.displayString) == ["/", "C:\\", "C:\\Users", "C:\\Users\\admin"])

        try browser.switchDrive("d")
        #expect(await eventually { await MainActor.run { browser.currentPath?.displayString == "D:\\" } })
        try browser.go(toUserInput: "C:\\Users")
        #expect(await eventually { await MainActor.run { browser.currentPath?.displayString == "C:\\Users" } })
        #expect(throws: RemotePathError.self) { try browser.switchDrive("12") }
        await h.session.disconnect()
    }

    @Test func driveNameParsing() throws {
        #expect(try BrowserModel.driveName(from: "d").display == "D:")
        #expect(try BrowserModel.driveName(from: " e:\\ ").display == "E:")
        #expect(try BrowserModel.driveName(from: "f:/").display == "F:")
        #expect(throws: RemotePathError.self) { try BrowserModel.driveName(from: "") }
        #expect(throws: RemotePathError.self) { try BrowserModel.driveName(from: "CD") }
    }

    @Test func reconnectShowsBannerAndRefreshesCurrentFolder() async throws {
        let (browser, h) = await makeBrowser()
        await h.transport.setListing(docs, .success([entry("x.md", .file, in: docs)]))
        #expect(await connected(browser))
        browser.open(docs)
        #expect(await eventually { await MainActor.run { browser.currentPath == docs } })

        // 列表時斷線 → 進入重連 → 回到原路徑並重新整理
        await h.transport.setListing(docs, .failure(TransportError.connectionLost))
        browser.refresh()
        #expect(await eventually { await MainActor.run {
            if case .reconnecting = browser.sessionState { return true } else { return false }
        } } || browser.sessionState.isConnected)
        await h.transport.setListing(docs, .success([entry("y.md", .file, in: docs)]))
        #expect(await eventually { await MainActor.run { browser.rows.map(\.displayName) == ["y.md"] } })
        #expect(browser.currentPath == docs)
        if case .reconnecting = browser.banner?.kind { Issue.record("重連成功後應移除重連提示") }
        await h.session.disconnect()
    }

    @Test func unknownHostKeyIsExposedForTrust() async throws {
        let (browser, h) = await makeBrowser()
        let challenge = HostKeyChallenge(alias: "test-host", hostPattern: "192.0.2.5", key: testKey(), otherKnownTypes: [])
        await h.transport.script(connect: [.failure(HostKeyError.unknown(challenge))])
        browser.connect()
        #expect(await eventually { await MainActor.run { browser.sessionState == .awaitingTrust(challenge) } })
        await browser.trust(challenge)
        #expect(await eventually { await MainActor.run { browser.currentPath == posixHome } })
        await h.session.disconnect()
    }
}

@MainActor
@Suite("HostListModel 主機清單")
struct HostListModelTests {
    func makeModel() throws -> (HostListModel, UserDefaults, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HostListModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = dir.appendingPathComponent("config")
        try "Host alpha\n  HostName 192.0.2.1\nHost beta gamma\nHost *\n  User x\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "HostListModelTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let manager = SessionManager(catalog: .explicit(configFile: config),
                                     resolver: StubResolver(result: .success(testProfile)),
                                     verifier: HostKeyVerifier(appTrustStore: dir.appendingPathComponent("known_hosts"), homeDirectory: dir),
                                     platformStore: InMemoryPlatformStore(),
                                     makeTransport: { MockTransport(home: posixHome) })
        return (HostListModel(manager: manager, defaults: defaults), defaults, config)
    }

    @Test func pinningIsPersistedAndSplitsSections() throws {
        let (model, defaults, _) = try makeModel()
        model.reload()
        #expect(model.aliases == ["alpha", "beta", "gamma"])
        model.setPinned(true, for: "gamma")
        model.setPinned(true, for: "alpha")
        model.setPinned(true, for: "alpha")
        #expect(model.pinnedAliases == ["gamma", "alpha"])
        #expect(model.otherAliases == ["beta"])
        #expect(defaults.stringArray(forKey: HostListModel.pinnedKey) == ["gamma", "alpha"])

        let restored = HostListModel(manager: model.manager, defaults: defaults)
        restored.reload()
        #expect(restored.pinnedAliases == ["gamma", "alpha"])
        restored.setPinned(false, for: "gamma")
        #expect(restored.pinnedAliases == ["alpha"])
    }

    @Test func reloadPicksUpConfigChangesAndKeepsBrowsers() throws {
        let (model, _, config) = try makeModel()
        let tab = BrowserTab(hosts: model)
        model.reload()
        model.setPinned(true, for: "beta")
        let browser = tab.browser(for: "alpha")
        #expect(tab.browser(for: "alpha") === browser)
        #expect(model.state(for: "beta") == .disconnected)

        try "Host alpha\nHost delta\n".write(to: config, atomically: true, encoding: .utf8)
        model.reload()
        #expect(model.aliases == ["alpha", "delta"])
        // 已移除的釘選不顯示，但保留紀錄
        #expect(model.pinnedAliases.isEmpty)
        #expect(model.pinned == ["beta"])
        #expect(tab.browser(for: "alpha") === browser)
    }
}
