import Foundation
import Observation
import RemoteKitCore

/// 所有標籤頁共用的主機資料（F1、F19）：alias、釘選、連線狀態、側邊欄資料夾。
/// 瀏覽狀態由各標籤頁的 `BrowserTab` 持有
@MainActor
@Observable
public final class HostListModel {
    /// `~/.ssh/config` 中的 alias（依出現順序）
    public private(set) var aliases: [String] = []
    /// 釘選順序（持久化；可能含已從設定檔移除的 alias）
    public private(set) var pinned: [String]

    @ObservationIgnored public let manager: SessionManager
    @ObservationIgnored private let defaults: UserDefaults
    /// 各主機的連線狀態；沒有標籤頁開啟過的主機不在其中
    private var states: [String: SessionState] = [:]
    @ObservationIgnored private var monitors: [String: Task<Void, Never>] = [:]
    /// 所有標籤頁的瀏覽狀態，用來同步資料夾變更
    @ObservationIgnored private var browsers: [WeakBrowser] = []
    /// 各主機的側邊欄資料夾（F19）
    public private(set) var sidebar: [String: SidebarHostRecord]
    @ObservationIgnored private let sidebarStore: any SidebarStore

    static let pinnedKey = "pinnedHosts"

    public init(manager: SessionManager, defaults: UserDefaults = .standard,
                sidebarStore: any SidebarStore = InMemorySidebarStore()) {
        self.manager = manager
        self.defaults = defaults
        self.pinned = defaults.stringArray(forKey: Self.pinnedKey) ?? []
        self.sidebarStore = sidebarStore
        self.sidebar = sidebarStore.load()
    }

    deinit {
        for monitor in monitors.values { monitor.cancel() }
    }

    /// 重新讀取 `~/.ssh/config`（F1「設定檔變更後可手動重新載入」）
    public func reload() {
        aliases = manager.aliases()
    }

    public var pinnedAliases: [String] { pinned.filter(aliases.contains) }
    public var otherAliases: [String] { aliases.filter { !pinned.contains($0) } }

    public func isPinned(_ alias: String) -> Bool { pinned.contains(alias) }

    public func setPinned(_ value: Bool, for alias: String) {
        if value {
            guard !pinned.contains(alias) else { return }
            pinned.append(alias)
        } else {
            pinned.removeAll { $0 == alias }
        }
        defaults.set(pinned, forKey: Self.pinnedKey)
    }

    // MARK: 瀏覽狀態（F20）

    private struct WeakBrowser {
        weak var browser: BrowserModel?
    }

    /// 為標籤頁建立瀏覽狀態。同一台主機的瀏覽狀態共用同一個 `HostSession`。
    /// 可能在 SwiftUI body 中被呼叫，因此不同步改變被觀察的狀態
    func makeBrowser(for alias: String) -> BrowserModel {
        let browser = BrowserModel(alias: alias, session: manager.session(for: alias),
                                   knownPlatform: manager.knownPlatform(for: alias))
        browser.onAddToSidebar = { [weak self] path in self?.addFolder(path, for: alias) }
        browser.onFilesChanged = { [weak self, weak browser] directory in
            self?.refreshBrowsers(showing: directory, on: alias, except: browser)
        }
        browser.start()
        browsers.removeAll { $0.browser == nil }
        browsers.append(WeakBrowser(browser: browser))
        monitor(alias)
        return browser
    }

    /// 遠端資料夾的內容由 App 變更後，重新整理所有停在該資料夾的標籤頁
    public func refreshBrowsers(showing directory: RemotePath, on alias: String, except origin: BrowserModel? = nil) {
        for browser in browsers.compactMap(\.browser) where browser.alias == alias && browser !== origin {
            browser.refresh(ifShowing: directory)
        }
    }

    /// 觀察連線狀態。每台主機只觀察一次，與開了幾個標籤頁無關
    private func monitor(_ alias: String) {
        guard monitors[alias] == nil else { return }
        let session = manager.session(for: alias)
        monitors[alias] = Task { [weak self] in
            for await state in await session.states() {
                guard let self else { return }
                self.apply(state, for: alias)
            }
        }
    }

    private func apply(_ state: SessionState, for alias: String) {
        guard states[alias] != state else { return }
        states[alias] = state
        if case let .connected(home) = state { refreshFolders(alias, home: home) }
    }

    /// 側邊欄燈號用；沒有標籤頁開啟過的主機視為未連線
    public func state(for alias: String) -> SessionState { states[alias] ?? .disconnected }

    public func platform(for alias: String) -> HostPlatform {
        if case let .connected(home) = states[alias] { return home.platform }
        return manager.knownPlatform(for: alias)
    }

    // MARK: 側邊欄資料夾（F19）

    /// 家目錄、常用資料夾、使用者加入的資料夾（依此順序；不含已移除者）
    public func folders(for alias: String) -> [SidebarFolder] {
        guard let record = sidebar[alias] else { return [] }
        let removed = Set(record.removed)
        var result = record.detected.compactMap(\.folder).filter { !removed.contains(StoredPath($0.path)) }
        var seen = Set(result.map(\.path))
        for path in record.custom.compactMap(\.path) where !seen.contains(path) {
            result.append(SidebarFolder(kind: .custom, path: path))
            seen.insert(path)
        }
        return result
    }

    /// 與目前路徑完全相符的側邊欄項目（反白用）
    public func folder(matching path: RemotePath?, for alias: String) -> SidebarFolder? {
        guard let path else { return nil }
        return folders(for: alias).first { $0.path == path }
    }

    public func isExpanded(_ alias: String) -> Bool { sidebar[alias]?.isExpanded ?? false }

    public func setExpanded(_ value: Bool, for alias: String) {
        guard isExpanded(alias) != value else { return }
        updateSidebar(alias) { $0.isExpanded = value }
    }

    public func addFolder(_ path: RemotePath, for alias: String) {
        let stored = StoredPath(path)
        updateSidebar(alias) { record in
            record.removed.removeAll { $0 == stored }
            record.isExpanded = true
            guard !record.detected.contains(where: { $0.path == stored }), !record.custom.contains(stored) else { return }
            record.custom.append(stored)
        }
    }

    public func removeFolder(_ folder: SidebarFolder, for alias: String) {
        guard folder.isRemovable else { return }
        let stored = StoredPath(folder.path)
        updateSidebar(alias) { record in
            if record.custom.contains(stored) {
                record.custom.removeAll { $0 == stored }
            } else if !record.removed.contains(stored) {
                record.removed.append(stored)
            }
        }
    }

    /// 連線成功後在背景偵測常用資料夾（只讀取）
    func refreshFolders(_ alias: String, home: RemotePath) {
        let session = manager.session(for: alias)
        Task { [weak self] in
            guard let folders = try? await session.withTransport({
                await StandardFolderDetector.detect(home: home, transport: $0)
            }), !folders.isEmpty, let self else { return }
            let detected = folders.map(StoredFolder.init)
            guard self.sidebar[alias]?.detected != detected else { return }
            self.updateSidebar(alias) { record in
                // 第一次偵測到時展開，讓使用者看見
                if record.detected.isEmpty { record.isExpanded = true }
                record.detected = detected
            }
        }
    }

    private func updateSidebar(_ alias: String, _ change: (inout SidebarHostRecord) -> Void) {
        var record = sidebar[alias] ?? SidebarHostRecord()
        change(&record)
        sidebar[alias] = record
        sidebarStore.save(sidebar)
    }

    public func disconnectAll() async {
        await manager.disconnectAll()
    }
}
