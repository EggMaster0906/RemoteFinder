import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

struct ContentView: View {
    let hosts: HostListModel
    let previews: PreviewController
    let transfers: TransferEngine
    let transferList: TransferListModel
    @State private var window: WindowState

    init(hosts: HostListModel, previews: PreviewController, transfers: TransferEngine, transferList: TransferListModel) {
        self.hosts = hosts
        self.previews = previews
        self.transfers = transfers
        self.transferList = transferList
        _window = State(initialValue: WindowState(hosts: hosts))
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
        .onChange(of: transferList.additions) { old, new in
            guard new > old, !window.isTransfersPresented else { return }
            // 由選單或右鍵選單觸發時，等選單收起後再打開，否則 popover 不會出現
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                window.isTransfersPresented = true
            }
        }
    }
}
