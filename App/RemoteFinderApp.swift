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
    @State private var coordinator = TabCoordinator()

    init() {
        // 有上次的視窗紀錄時，`restorationBehavior(.disabled)` 會讓 App 啟動後沒有任何視窗；
        // 讓 AppKit 忽略該紀錄，才會照常開啟第一個視窗
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        let engine = TransferEngine()
        _transfers = State(initialValue: engine)
        _transferList = State(initialValue: TransferListModel(engine: engine))
        _previews = State(initialValue: PreviewController.standard(scheduler: engine.scheduler))
    }

    var body: some Scene {
        WindowGroup("RemoteFinder", id: TabCoordinator.windowID, for: UUID.self) { request in
            ContentView(hosts: hosts, previews: previews, transfers: transfers, transferList: transferList,
                        coordinator: coordinator, request: request.wrappedValue)
                .frame(minWidth: 720, minHeight: 420)
                .task {
                    hosts.reload()
                    transferList.start()
                }
        }
        .defaultSize(width: 1080, height: 680)
        // 每次啟動都是一個乾淨的視窗，不自動連線到上次的主機
        .restorationBehavior(.disabled)
        .commands {
            SidebarCommands()
            ToolbarCommands()
            BrowserCommands(hosts: hosts, previews: previews, transfers: transfers, coordinator: coordinator)
        }
    }
}
