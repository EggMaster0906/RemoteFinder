import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

@main
struct RemoteFinderApp: App {
    @State private var hosts = HostListModel(manager: .standard(), sidebarStore: JSONSidebarStore.standard())
    /// 下載佇列與預覽共用的名額（§3.4：使用者操作 > Quick Look > 選取預取）
    @State private var transfers: TransferEngine
    @State private var transferList: TransferListModel
    @State private var previews: PreviewController

    init() {
        let engine = TransferEngine()
        _transfers = State(initialValue: engine)
        _transferList = State(initialValue: TransferListModel(engine: engine))
        _previews = State(initialValue: PreviewController.standard(scheduler: engine.scheduler))
    }

    var body: some Scene {
        Window("RemoteFinder", id: "main") {
            ContentView(hosts: hosts, previews: previews, transfers: transfers, transferList: transferList)
                .frame(minWidth: 720, minHeight: 420)
                .task {
                    hosts.reload()
                    transferList.start()
                }
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            SidebarCommands()
            ToolbarCommands()
            BrowserCommands(hosts: hosts, previews: previews, transfers: transfers)
        }
    }
}
