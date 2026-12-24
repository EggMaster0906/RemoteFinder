import Observation
import RemoteKitSession

/// 一個視窗的 UI 狀態：目前選取的主機與對話框。選單指令透過 focusedSceneValue 取得。
@MainActor
@Observable
final class WindowState {
    var selectedAlias: String?
    @ObservationIgnored weak var fileList: FileListTableView.Coordinator?
    var isGoToFolderPresented = false
    var isDrivePromptPresented = false
    /// 使用者按「取消」後不再自動跳出，直到主機狀態改變或使用者主動開啟
    var isTrustSheetPresented = false
    /// 傳輸面板（F10）
    var isTransfersPresented = false
}
