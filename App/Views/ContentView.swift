import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

struct ContentView: View {
    let hosts: HostListModel
    let previews: PreviewController
    let transfers: TransferEngine
    let transferList: TransferListModel
    @State private var window = WindowState()

    var body: some View {
        NavigationSplitView {
            HostSidebarView(hosts: hosts, window: window)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            if let alias = window.selectedAlias {
                FileBrowserView(browser: hosts.browser(for: alias), previews: previews, transfers: transfers, window: window)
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
        .onChange(of: window.selectedAlias) { _, alias in
            guard let alias else { return }
            let browser = hosts.browser(for: alias)
            // 點選主機即連線（§1「點進去像 Finder 一樣瀏覽」）；已連線或連線中則不動作
            switch browser.sessionState {
            case .disconnected, .failed: browser.connect()
            default: break
            }
        }
    }
}
