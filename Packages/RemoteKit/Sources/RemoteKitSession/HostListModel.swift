import Foundation
import Observation
import RemoteKitCore

/// 側邊欄的主機清單（F1）：alias、釘選、各主機的瀏覽狀態
@MainActor
@Observable
public final class HostListModel {
    /// `~/.ssh/config` 中的 alias（依出現順序）
    public private(set) var aliases: [String] = []
    /// 釘選順序（持久化；可能含已從設定檔移除的 alias）
    public private(set) var pinned: [String]

    @ObservationIgnored public let manager: SessionManager
    @ObservationIgnored private let defaults: UserDefaults
    /// 每台主機一個瀏覽狀態，切換主機時保留位置。
    /// 不直接觀察：`browser(for:)` 可能在 SwiftUI body 中被呼叫，不能在此時改變被觀察的狀態
    @ObservationIgnored private var browsers: [String: BrowserModel] = [:]
    /// 建立新的瀏覽狀態後（下一個 run loop）遞增，讓側邊欄燈號重新讀取
    private var browserRevision = 0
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

    /// 取得（必要時建立）該主機的瀏覽狀態
    public func browser(for alias: String) -> BrowserModel {
        if let existing = browsers[alias] { return existing }
        let browser = BrowserModel(alias: alias, session: manager.session(for: alias),
                                   knownPlatform: manager.knownPlatform(for: alias))
        browser.onConnected = { [weak self] home in self?.refreshFolders(alias, home: home) }
        browser.onAddToSidebar = { [weak self] path in self?.addFolder(path, for: alias) }
        browser.start()
        browsers[alias] = browser
        Task { @MainActor [weak self] in self?.browserRevision += 1 }
        return browser
    }

    /// 側邊欄燈號用；尚未建立瀏覽狀態的主機視為未連線
    public func state(for alias: String) -> SessionState {
        _ = browserRevision
        return browsers[alias]?.sessionState ?? .disconnected
    }

    public func platform(for alias: String) -> HostPlatform {
        _ = browserRevision
        return browsers[alias]?.platform ?? manager.knownPlatform(for: alias)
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

    /// 側邊欄點選資料夾：必要時連線，再前往
    public func open(_ folder: SidebarFolder, for alias: String) {
        browser(for: alias).navigate(to: folder.path)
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
