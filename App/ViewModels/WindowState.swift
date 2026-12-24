import AppKit
import Observation
import RemoteKitSession

/// 一個標籤頁（視窗）的 UI 狀態：瀏覽狀態與對話框。選單指令透過 focusedSceneValue 取得。
@MainActor
@Observable
final class WindowState {
    let tab: BrowserTab
    @ObservationIgnored let coordinator: TabCoordinator
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var responder: TabWindowResponder?
    @ObservationIgnored weak var fileList: FileListTableView.Coordinator?
    var isGoToFolderPresented = false
    var isDrivePromptPresented = false
    /// 使用者按「取消」後不再自動跳出，直到主機狀態改變或使用者主動開啟
    var isTrustSheetPresented = false
    /// 傳輸面板（F10）
    var isTransfersPresented = false

    init(hosts: HostListModel, coordinator: TabCoordinator) {
        tab = BrowserTab(hosts: hosts)
        self.coordinator = coordinator
    }

    /// 是否為最前面的標籤頁
    var isFront: Bool { coordinator.front === self }

    /// 回到剛開啟 App 時的畫面
    func returnToHostChooser() {
        isGoToFolderPresented = false
        isDrivePromptPresented = false
        isTrustSheetPresented = false
        isTransfersPresented = false
        tab.reset()
    }
}
