import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH
@testable import RemoteKitSession

func p(_ s: String, _ platform: HostPlatform = .posix) -> RemotePath { try! RemotePath(sftpString: s, platform: platform) }

@Suite("StandardFolderDetector 常用資料夾偵測")
struct StandardFolderDetectorTests {
    @Test func parsesUserDirs() {
        let text = """
        # This file is written by xdg-user-dirs-update
        XDG_DESKTOP_DIR="$HOME/桌面"
        XDG_DOWNLOAD_DIR="$HOME/下載"
        XDG_TEMPLATES_DIR="$HOME/"
        XDG_DOCUMENTS_DIR="/data/docs"
        """
        let dirs = StandardFolderDetector.parseUserDirs(text)
        #expect(dirs["XDG_DESKTOP_DIR"] == "$HOME/桌面")
        #expect(dirs["XDG_DOCUMENTS_DIR"] == "/data/docs")
        let home = p("/home/u")
        #expect(StandardFolderDetector.resolveXDG("$HOME/桌面", home: home) == p("/home/u/桌面"))
        #expect(StandardFolderDetector.resolveXDG("$HOME/a/b", home: home) == p("/home/u/a/b"))
        #expect(StandardFolderDetector.resolveXDG("/data/docs", home: home) == p("/data/docs"))
        #expect(StandardFolderDetector.resolveXDG("$HOME/", home: home) == home)
        #expect(StandardFolderDetector.resolveXDG("relative", home: home) == nil)
    }

    @Test func posixUsesXDGThenEnglishFallback() async {
        let home = p("/home/u")
        let t = MockTransport(home: home)
        await t.setFile(p("/home/u/.config/user-dirs.dirs"),
                        "XDG_DESKTOP_DIR=\"$HOME/桌面\"\nXDG_DOWNLOAD_DIR=\"$HOME/下載\"\nXDG_DOCUMENTS_DIR=\"$HOME/\"\n")
        // 下載的 XDG 位置不存在 → 改用 Downloads；文件指向家目錄 → 改用 Documents（也不存在 → 不列出）
        await t.setDirectories([p("/home/u/桌面"), p("/home/u/Downloads")])
        let found = await StandardFolderDetector.detect(home: home, transport: t)
        #expect(found.map(\.kind) == [.home, .desktop, .downloads])
        #expect(found.map(\.path) == [home, p("/home/u/桌面"), p("/home/u/Downloads")])
        #expect(found.map(\.title) == ["u", "桌面", "下載"])
    }

    @Test func posixWithoutUserDirsUsesEnglishNames() async {
        let home = p("/Users/me")
        let t = MockTransport(home: home)
        await t.setDirectories([p("/Users/me/Desktop"), p("/Users/me/Documents"), p("/Users/me/Downloads")])
        let found = await StandardFolderDetector.detect(home: home, transport: t)
        #expect(found.map(\.kind) == [.home, .desktop, .documents, .downloads])
    }

    @Test func windowsPrefersStandardThenOneDrive() async {
        let home = p("/C:/Users/admin", .windows)
        let t = MockTransport(home: home)
        await t.setDirectories([p("/C:/Users/admin/OneDrive/Desktop", .windows), p("/C:/Users/admin/Documents", .windows),
                                p("/C:/Users/admin/OneDrive/Documents", .windows)])
        let found = await StandardFolderDetector.detect(home: home, transport: t)
        #expect(found.map(\.path) == [home, p("/C:/Users/admin/OneDrive/Desktop", .windows), p("/C:/Users/admin/Documents", .windows)])
        #expect(found.map(\.kind) == [.home, .desktop, .documents])
    }

    @Test func fileWithFolderNameIsIgnored() async {
        let home = p("/home/u")
        let t = MockTransport(home: home)
        await t.setDirectories([])
        await t.setFile(p("/home/u/Desktop"), "not a folder")
        let found = await StandardFolderDetector.detect(home: home, transport: t)
        #expect(found.map(\.kind) == [.home])
    }

    @Test func storedPathRoundTripsNonUTF8() throws {
        let raw = RemoteName(raw: Data([0xA4, 0xA4, 0xA4, 0xE5]))!
        let path = p("/home/u").appending(raw)
        let data = try JSONEncoder().encode(StoredPath(path))
        #expect(try JSONDecoder().decode(StoredPath.self, from: data).path == path)
    }
}

@MainActor
@Suite("HostListModel 側邊欄資料夾")
struct SidebarFolderModelTests {
    func makeModel(store: any SidebarStore = InMemorySidebarStore(),
                   transport: MockTransport = MockTransport(home: posixHome)) throws -> HostListModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarFolderTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = dir.appendingPathComponent("config")
        try "Host alpha\n  HostName 192.0.2.1\n".write(to: config, atomically: true, encoding: .utf8)
        var configuration = HostSession.Configuration()
        configuration.keepaliveInterval = .seconds(60)
        let manager = SessionManager(catalog: .explicit(configFile: config),
                                     resolver: StubResolver(result: .success(testProfile)),
                                     verifier: HostKeyVerifier(appTrustStore: dir.appendingPathComponent("known_hosts"), homeDirectory: dir),
                                     platformStore: InMemoryPlatformStore(), configuration: configuration,
                                     makeTransport: { transport })
        let model = HostListModel(manager: manager, defaults: UserDefaults(suiteName: "SidebarFolderTests-\(UUID().uuidString)")!,
                                  sidebarStore: store)
        model.reload()
        return model
    }

    @Test func detectsAfterConnectAndExpandsFirstTime() async throws {
        let transport = MockTransport(home: posixHome)
        await transport.setDirectories([p("/home/u/Downloads")])
        let model = try makeModel(transport: transport)
        #expect(model.folders(for: "alpha").isEmpty)
        let tab = BrowserTab(hosts: model)
        tab.select("alpha")
        #expect(await eventually { await MainActor.run { model.folders(for: "alpha").count == 2 } })
        #expect(model.folders(for: "alpha").map(\.kind) == [.home, .downloads])
        #expect(model.isExpanded("alpha"))
        await model.disconnectAll()
    }

    @Test func addRemoveAndPersist() async throws {
        let store = InMemorySidebarStore()
        let transport = MockTransport(home: posixHome)
        await transport.setDirectories([p("/home/u/Desktop")])
        let model = try makeModel(store: store, transport: transport)
        let tab = BrowserTab(hosts: model)
        tab.select("alpha")
        #expect(await eventually { await MainActor.run { model.folders(for: "alpha").count == 2 } })

        let projects = p("/home/u/projects")
        model.addFolder(projects, for: "alpha")
        model.addFolder(projects, for: "alpha")
        model.addFolder(posixHome, for: "alpha")
        #expect(model.folders(for: "alpha").map(\.path) == [posixHome, p("/home/u/Desktop"), projects])

        // 移除自動偵測的桌面與自訂資料夾；家目錄不能移除
        let folders = model.folders(for: "alpha")
        model.removeFolder(folders[1], for: "alpha")
        model.removeFolder(folders[2], for: "alpha")
        model.removeFolder(folders[0], for: "alpha")
        #expect(model.folders(for: "alpha").map(\.path) == [posixHome])

        // 重新加入已移除的常用資料夾 → 恢復顯示
        model.addFolder(p("/home/u/Desktop"), for: "alpha")
        #expect(model.folders(for: "alpha").map(\.kind) == [.home, .desktop])

        model.setExpanded(false, for: "alpha")
        let restored = try makeModel(store: store)
        #expect(restored.folders(for: "alpha").map(\.kind) == [.home, .desktop])
        #expect(!restored.isExpanded("alpha"))
        await model.disconnectAll()
    }

    @Test func openingFolderWhileDisconnectedConnectsThenNavigates() async throws {
        let transport = MockTransport(home: posixHome)
        let downloads = p("/home/u/Downloads")
        await transport.setListing(downloads, .success([entry("a.zip", .file, in: downloads)]))
        await transport.setDirectories([])
        let model = try makeModel(transport: transport)
        let tab = BrowserTab(hosts: model)
        let browser = tab.browser(for: "alpha")
        tab.open(downloads, on: "alpha")
        #expect(await eventually { await MainActor.run { browser.currentPath == downloads && !browser.isLoading } })
        #expect(browser.rows.map(\.displayName) == ["a.zip"])
        #expect(model.folder(matching: browser.currentPath, for: "alpha") == nil)
        // 偵測完成後，目前路徑與側邊欄的「下載」相符
        await transport.setDirectories([downloads])
        model.refreshFolders("alpha", home: posixHome)
        #expect(await eventually { await MainActor.run { model.folder(matching: browser.currentPath, for: "alpha")?.kind == .downloads } })
        await model.disconnectAll()
    }

    @Test func missingFolderFallsBackToHome() async throws {
        let transport = MockTransport(home: posixHome)
        let gone = p("/home/u/gone")
        await transport.setListing(gone, .failure(TransportError.noSuchFile("/home/u/gone")))
        let model = try makeModel(transport: transport)
        let tab = BrowserTab(hosts: model)
        let browser = tab.browser(for: "alpha")
        tab.open(gone, on: "alpha")
        #expect(await eventually { await MainActor.run { browser.currentPath == posixHome && !browser.isLoading } })
        #expect(browser.banner?.message == "找不到檔案或資料夾：/home/u/gone")
        await model.disconnectAll()
    }
}

@MainActor
@Suite("BrowserModel 加入側邊欄")
struct BrowserSidebarCandidateTests {
    @Test func candidatesAreSelectedFoldersOrCurrentFolder() async throws {
        let h = Harness(home: posixHome, keepalive: .seconds(60))
        await h.transport.setListing(posixHome, .success([entry("Docs", .directory), entry("a.txt", .file)]))
        let browser = BrowserModel(alias: "test-host", session: h.session)
        browser.connect()
        #expect(await eventually { await MainActor.run { browser.currentPath != nil && !browser.isLoading } })
        #expect(browser.sidebarCandidates == [posixHome])
        browser.selection = Set(browser.rows.map(\.id))
        #expect(browser.sidebarCandidates == [p("/home/u/Docs")])
        browser.selection = [browser.rows[1].id]
        #expect(browser.sidebarCandidates.isEmpty)
        var added: [RemotePath] = []
        browser.onAddToSidebar = { added.append($0) }
        browser.addToSidebar([posixHome])
        #expect(added == [posixHome])
        await h.session.disconnect()
    }
}
