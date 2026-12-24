import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

@MainActor
private final class WeakBrowser {
    weak var browser: BrowserModel?
    init(_ browser: BrowserModel) { self.browser = browser }
}

@MainActor
@Suite("BrowserTab 標籤頁")
struct BrowserTabTests {
    let docs = p("/home/u/Docs")
    let other = p("/home/u/Other")

    /// 所有主機共用同一個假 transport
    func makeHosts() async throws -> (HostListModel, MockTransport) {
        let transport = MockTransport(home: posixHome)
        await transport.setDirectories([docs, other])
        await transport.setListing(posixHome, .success([entry("Docs", .directory), entry("a.txt", .file), entry(".env", .file)]))
        await transport.setListing(docs, .success([entry("x.md", .file, in: docs)]))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BrowserTabTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = dir.appendingPathComponent("config")
        try "Host alpha beta\n  HostName 192.0.2.1\n".write(to: config, atomically: true, encoding: .utf8)
        var configuration = HostSession.Configuration()
        configuration.keepaliveInterval = .seconds(60)
        let manager = SessionManager(catalog: .explicit(configFile: config),
                                     resolver: StubResolver(result: .success(testProfile)),
                                     verifier: HostKeyVerifier(appTrustStore: dir.appendingPathComponent("known_hosts"), homeDirectory: dir),
                                     platformStore: InMemoryPlatformStore(), configuration: configuration,
                                     makeTransport: { transport })
        let hosts = HostListModel(manager: manager, defaults: UserDefaults(suiteName: "BrowserTabTests-\(UUID().uuidString)")!)
        hosts.reload()
        return (hosts, transport)
    }

    func shows(_ path: RemotePath, _ browser: BrowserModel) async -> Bool {
        await eventually { await MainActor.run { browser.currentPath == path && !browser.isLoading } }
    }

    @Test func tabsBrowseIndependentlyOverOneConnection() async throws {
        let (hosts, transport) = try await makeHosts()
        let first = BrowserTab(hosts: hosts), second = BrowserTab(hosts: hosts)
        #expect(first.currentBrowser == nil)
        first.select("alpha")
        let a = try #require(first.currentBrowser)
        #expect(await shows(posixHome, a))

        second.open(try #require(first.destination(for: docs)))
        let b = try #require(second.currentBrowser)
        #expect(a !== b)
        #expect(a.session === b.session)
        #expect(await shows(docs, b))
        #expect(a.currentPath == posixHome)
        #expect(!b.canGoBack)

        b.showHidden = true
        b.sortOrder = BrowserSortOrder(.size, ascending: false)
        #expect(!a.showHidden)
        #expect(a.sortOrder == .default)
        #expect(await transport.connectCount == 1)
        await hosts.disconnectAll()
    }

    @Test func newTabDoesNotReconnectHostAwaitingTrust() async throws {
        let (hosts, transport) = try await makeHosts()
        let challenge = HostKeyChallenge(alias: "alpha", hostPattern: "192.0.2.1", key: testKey(), otherKnownTypes: [])
        await transport.script(connect: [.failure(HostKeyError.unknown(challenge))])
        let first = BrowserTab(hosts: hosts), second = BrowserTab(hosts: hosts)
        first.select("alpha")
        #expect(await eventually { await MainActor.run { hosts.state(for: "alpha") == .awaitingTrust(challenge) } })
        second.select("alpha")
        let b = second.browser(for: "alpha")
        #expect(await eventually { await MainActor.run { b.sessionState == .awaitingTrust(challenge) } })
        #expect(await transport.connectCount == 1)
        await hosts.disconnectAll()
    }

    @Test func newTabStartsAtHomeAndInheritsDisplaySettings() async throws {
        let (hosts, _) = try await makeHosts()
        let source = BrowserTab(hosts: hosts)
        #expect(source.destination() == nil)
        source.open(docs, on: "alpha")
        let browser = try #require(source.currentBrowser)
        #expect(await shows(docs, browser))
        browser.showHidden = true
        browser.sortOrder = BrowserSortOrder(.modified, ascending: false)

        let destination = try #require(source.destination())
        #expect(destination == .init(alias: "alpha", sortOrder: BrowserSortOrder(.modified, ascending: false), showHidden: true))
        let tab = BrowserTab(hosts: hosts)
        tab.open(destination)
        let opened = try #require(tab.currentBrowser)
        #expect(await shows(posixHome, opened))
        #expect(opened.showHidden)
        #expect(opened.sortOrder == browser.sortOrder)
        #expect(opened.rows.count == 3)
        // 側邊欄可在新標籤頁開啟其他主機的資料夾
        #expect(source.destination(for: other, on: "beta")?.alias == "beta")
        await hosts.disconnectAll()
    }

    @Test func disconnectAffectsAllTabsAndEachReturnsToItsFolder() async throws {
        let (hosts, _) = try await makeHosts()
        let first = BrowserTab(hosts: hosts), second = BrowserTab(hosts: hosts)
        first.select("alpha")
        second.open(docs, on: "alpha")
        let a = first.browser(for: "alpha"), b = second.browser(for: "alpha")
        #expect(await shows(posixHome, a))
        #expect(await shows(docs, b))

        a.disconnect()
        #expect(await eventually { await MainActor.run { a.sessionState == .disconnected && b.sessionState == .disconnected } })
        #expect(await eventually { await MainActor.run { hosts.state(for: "alpha") == .disconnected } })
        let shownA = a.contentVersion, shownB = b.contentVersion
        b.connect()
        #expect(await eventually { await MainActor.run { a.contentVersion > shownA && b.contentVersion > shownB } })
        #expect(a.currentPath == posixHome)
        #expect(b.currentPath == docs)
        await hosts.disconnectAll()
    }

    @Test func resetReturnsToHostChooserAndKeepsConnection() async throws {
        let (hosts, transport) = try await makeHosts()
        let tab = BrowserTab(hosts: hosts)
        tab.open(docs, on: "alpha")
        #expect(await shows(docs, tab.browser(for: "alpha")))
        let released = WeakBrowser(tab.browser(for: "alpha"))
        tab.reset()
        #expect(tab.selectedAlias == nil)
        #expect(await eventually { await MainActor.run { released.browser == nil } })
        #expect(await eventually { await MainActor.run { hosts.state(for: "alpha").isConnected } })
        #expect(await transport.disconnectCount == 0)
        // 再次選取同一台主機時從家目錄開始
        tab.select("alpha")
        #expect(await shows(posixHome, tab.browser(for: "alpha")))
        #expect(await transport.connectCount == 1)
        await hosts.disconnectAll()
    }

    @Test func closedTabReleasesItsBrowsers() async throws {
        let (hosts, _) = try await makeHosts()
        let released: WeakBrowser
        do {
            let tab = BrowserTab(hosts: hosts)
            tab.select("alpha")
            #expect(await shows(posixHome, tab.browser(for: "alpha")))
            released = WeakBrowser(tab.browser(for: "alpha"))
        }
        #expect(await eventually { await MainActor.run { released.browser == nil } })
        #expect(hosts.state(for: "alpha").isConnected)
        await hosts.disconnectAll()
    }

    @Test func fileChangesRefreshOtherTabsShowingTheFolder() async throws {
        let (hosts, transport) = try await makeHosts()
        let first = BrowserTab(hosts: hosts), second = BrowserTab(hosts: hosts), elsewhere = BrowserTab(hosts: hosts)
        for tab in [first, second] { tab.open(docs, on: "alpha") }
        elsewhere.select("alpha")
        let a = first.browser(for: "alpha"), b = second.browser(for: "alpha"), c = elsewhere.browser(for: "alpha")
        #expect(await shows(docs, a))
        #expect(await shows(docs, b))
        #expect(await shows(posixHome, c))
        let version = c.contentVersion

        await transport.setListing(docs, .success([entry("x.md", .file, in: docs), entry("New", .directory, in: docs)]))
        await a.makeDirectory(named: "New2", in: docs)
        #expect(await eventually { await MainActor.run { a.rows.count == 2 && b.rows.count == 2 } })

        // 上傳完成時沒有來源標籤頁，全部同步
        await transport.setListing(docs, .success([]))
        hosts.refreshBrowsers(showing: docs, on: "alpha")
        #expect(await eventually { await MainActor.run { a.rows.isEmpty && b.rows.isEmpty } })
        #expect(c.contentVersion == version)
        await hosts.disconnectAll()
    }

    @Test func fileChangesDoNotCancelNavigation() async throws {
        let (hosts, _) = try await makeHosts()
        let tab = BrowserTab(hosts: hosts)
        tab.open(docs, on: "alpha")
        let browser = tab.browser(for: "alpha")
        #expect(await shows(docs, browser))
        browser.open(other)
        hosts.refreshBrowsers(showing: docs, on: "alpha")
        #expect(await shows(other, browser))
        await hosts.disconnectAll()
    }

    @Test func directoryHandlerReplacesNavigation() async throws {
        let (hosts, transport) = try await makeHosts()
        await transport.setListing(posixHome, .success([entry("Docs", .directory), entry("link", .symlink)]))
        await transport.setDirectories([docs, p("/home/u/link")])
        let tab = BrowserTab(hosts: hosts)
        tab.select("alpha")
        let browser = tab.browser(for: "alpha")
        #expect(await shows(posixHome, browser))
        var opened: [RemotePath] = []
        for row in browser.rows {
            #expect(browser.open(row) { opened.append($0) })
            await browser.linkOpenTask?.value
        }
        #expect(opened == [docs, p("/home/u/link")])
        #expect(browser.currentPath == posixHome)
        await hosts.disconnectAll()
    }
}
