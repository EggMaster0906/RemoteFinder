import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

struct ContentView: View {
    let hosts: HostListModel
    let previews: PreviewController
    let transfers: TransferEngine
    let transferList: TransferListModel
    private let request: UUID?
    @State private var window: WindowState
    @Environment(\.openWindow) private var openWindow

    init(hosts: HostListModel, previews: PreviewController, transfers: TransferEngine, transferList: TransferListModel,
         coordinator: TabCoordinator, request: UUID?) {
        self.hosts = hosts
        self.previews = previews
        self.transfers = transfers
        self.transferList = transferList
        self.request = request
        _window = State(initialValue: WindowState(hosts: hosts, coordinator: coordinator))
    }

    var body: some View {
        NavigationSplitView {
            HostSidebarView(hosts: hosts, window: window)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            if let alias = window.tab.selectedAlias {
                FileBrowserView(browser: window.tab.browser(for: alias), previews: previews, transfers: transfers, window: window)
                    .id(alias)
            } else {
                ContentUnavailableView {
                    Label("選擇主機", systemImage: "server.rack")
                } description: {
                    if hosts.aliases.isEmpty {
                        Text("在 ~/.ssh/config 加入 Host 設定後，選擇「主機 > 重新載入主機清單」。")
                    } else {
                        Text("從側邊欄選擇一台主機開始瀏覽。")
                    }
                }
                .navigationTitle("主機")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                TransferToolbarButton(transfers: transferList, window: window)
            }
        }
        .focusedSceneValue(\.windowState, window)
        .background(TabWindowAttachment(state: window, request: request, toolTip: toolTip))
        .onAppear {
            window.coordinator.openWindow = openWindow
            window.coordinator.start(window, request: request)
        }
        .onChange(of: transferList.additions) { old, new in
            // 傳輸由所有標籤頁共用；只在最前面的標籤頁打開面板
            guard new > old, window.isFront, !window.isTransfersPresented else { return }
            // 由選單或右鍵選單觸發時，等選單收起後再打開，否則 popover 不會出現
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                window.isTransfersPresented = true
            }
        }
    }
    /// 標籤頁的說明：主機與完整路徑，用來分辨同名資料夾
    private var toolTip: String? {
        guard let alias = window.tab.selectedAlias else { return nil }
        guard let path = window.tab.browser(for: alias).currentPath else { return alias }
        return "\(alias):\(path.displayString)"
    }
}
