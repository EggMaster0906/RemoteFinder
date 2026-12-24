import Foundation
import Observation
import RemoteKitCore

/// 一個標籤頁的瀏覽狀態（F20）：目前選取的主機，以及各主機各自的瀏覽位置。
/// 連線、釘選與側邊欄資料夾由所有標籤頁共用的 `HostListModel` 提供。
@MainActor
@Observable
public final class BrowserTab {
    /// 新標籤頁要顯示的位置，以及從來源標籤頁沿用的顯示設定
    public struct Destination: Equatable, Sendable {
        public var alias: String
        /// nil 代表家目錄
        public var path: RemotePath?
        public var sortOrder: BrowserSortOrder
        public var showHidden: Bool

        public init(alias: String, path: RemotePath? = nil, sortOrder: BrowserSortOrder = .default, showHidden: Bool = false) {
            self.alias = alias
            self.path = path
            self.sortOrder = sortOrder
            self.showHidden = showHidden
        }
    }

    @ObservationIgnored public let hosts: HostListModel
    /// 選取的主機；nil 時顯示「選擇主機」
    public private(set) var selectedAlias: String?
    /// 每台主機一個瀏覽狀態，切換主機時保留位置。
    /// 不直接觀察：`browser(for:)` 可能在 SwiftUI body 中被呼叫，不能在此時改變被觀察的狀態
    @ObservationIgnored private var browsers: [String: BrowserModel] = [:]
    @ObservationIgnored private var sortOrder: BrowserSortOrder = .default
    @ObservationIgnored private var showHidden = false

    public init(hosts: HostListModel) {
        self.hosts = hosts
    }

    /// 取得（必要時建立）該主機在這個標籤頁的瀏覽狀態
    public func browser(for alias: String) -> BrowserModel {
        if let existing = browsers[alias] { return existing }
        let browser = hosts.makeBrowser(for: alias)
        browser.sortOrder = sortOrder
        browser.showHidden = showHidden
        browsers[alias] = browser
        return browser
    }

    public var currentBrowser: BrowserModel? { selectedAlias.map(browser(for:)) }

    /// 選取主機並連線（§1「點進去像 Finder 一樣瀏覽」）；已連線或連線中則只切換畫面
    public func select(_ alias: String) {
        if selectedAlias != alias { selectedAlias = alias }
        let browser = browser(for: alias)
        // 以共用的連線狀態判斷：新建立的瀏覽狀態尚未收到狀態，
        // 若主機正在等待指紋確認，多連線一次會讓確認視窗重複跳出
        switch hosts.state(for: alias) {
        case .disconnected, .failed: browser.connect()
        default: break
        }
    }

    /// 選取主機並前往資料夾；必要時先連線
    public func open(_ path: RemotePath, on alias: String) {
        if selectedAlias != alias { selectedAlias = alias }
        browser(for: alias).navigate(to: path)
    }

    /// 新標籤頁的起始位置
    public func open(_ destination: Destination) {
        sortOrder = destination.sortOrder
        showHidden = destination.showHidden
        if let path = destination.path {
            open(path, on: destination.alias)
        } else {
            select(destination.alias)
        }
    }

    /// 從這個標籤頁開新標籤頁時的位置：同一台主機的 `path`，nil 為家目錄。尚未選取主機時回傳 nil
    public func destination(for path: RemotePath? = nil, on alias: String? = nil) -> Destination? {
        guard let target = alias ?? selectedAlias else { return nil }
        let source = currentBrowser
        return Destination(alias: target, path: path, sortOrder: source?.sortOrder ?? sortOrder,
                           showHidden: source?.showHidden ?? showHidden)
    }

    /// 回到剛開啟 App 時的「選擇主機」畫面。瀏覽狀態清除，連線與傳輸不受影響
    public func reset() {
        selectedAlias = nil
        browsers.removeAll()
        sortOrder = .default
        showHidden = false
    }
}
