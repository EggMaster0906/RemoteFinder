import AppKit
import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

extension FocusedValues {
    @Entry var browser: BrowserModel?
    @Entry var windowState: WindowState?
}

/// 選單列指令。工具列上的每個項目在這裡都有對應指令（HIG：toolbars.md › Desktop）。
struct BrowserCommands: Commands {
    let hosts: HostListModel
    let previews: PreviewController
    let transfers: TransferEngine
    let coordinator: TabCoordinator
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.browser) private var browser
    @FocusedValue(\.windowState) private var window

    private var isConnected: Bool { browser?.sessionState.isConnected ?? false }

    var body: some Commands {
        // 標籤頁與視窗（F20）
        CommandGroup(replacing: .newItem) {
            Button("新增標籤頁") {
                coordinator.openWindow = openWindow
                coordinator.openTab(coordinator.front?.tab.destination(), from: coordinator.front)
            }
            .keyboardShortcut("t", modifiers: .command)
            Button("新增視窗") {
                coordinator.openWindow = openWindow
                coordinator.openWindow(coordinator.front?.tab.destination())
            }
            .keyboardShortcut("n", modifiers: .command)
            Divider()
        }
        CommandGroup(replacing: .saveItem) {
            Button("關閉標籤頁") { coordinator.closeTab(NSApp.keyWindow) }
                .keyboardShortcut("w", modifiers: .command)
            Button("關閉視窗") { coordinator.closeWindow(NSApp.keyWindow) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Button("關閉所有視窗") { coordinator.closeAllWindows() }
                .keyboardShortcut("w", modifiers: [.command, .option])
        }

        // 檔案
        CommandGroup(after: .newItem) {
            Button("在新標籤頁中打開") {
                guard let browser else { return }
                window?.openInNewTabs(browser.selectedRows.compactMap { $0.item?.path }, on: browser.alias)
            }
            .disabled(!isConnected || browser?.selectedRows.isEmpty != false ||
                      browser?.selectedRows.allSatisfy(\.isDirectory) != true)

            Button("下載") {
                if let browser { Downloader.download(Downloader.downloadable(browser.selectedRows), from: browser, transfers: transfers) }
            }
            .disabled(!isConnected || Downloader.downloadable(browser?.selectedRows ?? []).isEmpty)

            Button("新增資料夾…") {
                if let browser { RemoteEditActions.newFolder(in: browser, window: window?.fileList?.table?.window) }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(browser?.canModifyFiles != true)

            Button("重新命名") {
                if let browser, window?.fileList?.renameSelection(in: browser) != true { NSSound.beep() }
            }
            .disabled(browser?.canModifyFiles != true || browser?.selectedRows.count != 1 ||
                      browser?.selectedRows.first?.item == nil)

            Button("刪除…") {
                guard let browser, let list = window?.fileList, !list.isRenaming else { return }
                RemoteEditActions.confirmDeletion(RemoteEditActions.items(in: browser.selectedRows),
                                                  in: browser, window: list.table?.window)
            }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(browser?.canModifyFiles != true || RemoteEditActions.items(in: browser?.selectedRows ?? []).isEmpty)
            Divider()

            Button("加入側邊欄") {
                if let browser { browser.addToSidebar(browser.sidebarCandidates) }
            }
            .keyboardShortcut("t", modifiers: [.control, .command])
            .disabled(!isConnected || (browser?.sidebarCandidates.isEmpty ?? true))

            Button("複製遠端路徑") {
                guard let browser else { return }
                let path = RemotePathActions.copyTarget(browser.selectedRows, current: browser.currentPath)
                RemotePathActions.copy(path, alias: browser.alias)
            }
            .disabled(!RemotePathActions.canCopy(browser?.selectedRows ?? [], current: browser?.currentPath))

            Button("複製純路徑") {
                guard let browser else { return }
                let path = RemotePathActions.copyTarget(browser.selectedRows, current: browser.currentPath)
                RemotePathActions.copy(path)
            }
            .disabled(!RemotePathActions.canCopy(browser?.selectedRows ?? [], current: browser?.currentPath))

            Button("在此開啟終端機") {
                guard let browser else { return }
                let path = RemotePathActions.terminalTarget(browser.selectedRows, current: browser.currentPath)
                RemotePathActions.openTerminal(at: path, browser: browser)
            }
            .disabled(!isConnected || RemotePathActions.terminalTarget(browser?.selectedRows ?? [],
                                                                        current: browser?.currentPath)?.clipboardString() == nil)
        }

        // 預覽快取（§3.4）：App 選單，位置同其他 App 的「清除快取」類項目
        CommandGroup(after: .appSettings) {
            Button("清除預覽快取") { Task { await previews.clearCache() } }
        }

        // 顯示方式
        CommandGroup(before: .toolbar) {
            Button("顯示傳輸") { window?.isTransfersPresented.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(window == nil)
            Divider()

            Button(browser?.showHidden == true ? "隱藏隱藏檔" : "顯示隱藏檔") {
                browser?.showHidden.toggle()
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(browser == nil)

            Button("重新整理") { browser?.refresh() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!isConnected || browser?.currentPath == nil)
            Divider()
        }

        CommandMenu("前往") {
            Button("上一頁") { browser?.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!(browser?.canGoBack ?? false))
            Button("下一頁") { browser?.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!(browser?.canGoForward ?? false))
            Button("上層資料夾") { browser?.goUp() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(!(browser?.canGoUp ?? false))
            Button("打開") {
                if let row = browser?.selectedRows.first { browser?.open(row) }
            }
            .keyboardShortcut(.downArrow, modifiers: .command)
            .disabled(!isConnected || browser?.selectedRows.count != 1)
            Divider()
            Button("家目錄") { browser?.goHome() }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!isConnected)
            Button("前往資料夾…") { window?.isGoToFolderPresented = true }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!isConnected)
            if browser?.platform == .windows {
                Button("切換磁碟…") { window?.isDrivePromptPresented = true }
                    .disabled(!isConnected)
            }
        }

        CommandMenu("主機") {
            if let browser {
                if browser.sessionState.isConnected {
                    Button("中斷連線") { browser.disconnect() }
                } else {
                    Button("連線") { browser.connect() }
                }
                Button(hosts.isPinned(browser.alias) ? "取消釘選" : "釘選") {
                    hosts.setPinned(!hosts.isPinned(browser.alias), for: browser.alias)
                }
                Divider()
            }
            Button("重新載入主機清單") { hosts.reload() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
        }
    }
}
