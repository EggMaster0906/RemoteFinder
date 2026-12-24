import AppKit
import RemoteKitCore
import RemoteKitSession

enum RemoteEditActions {
    static func items(in rows: [BrowserRow]) -> [RemoteItem] {
        let items = rows.compactMap(\.item)
        return items.count == rows.count ? items : []
    }

    static func newFolder(in browser: BrowserModel, window: NSWindow?) {
        guard browser.canModifyFiles, let directory = browser.currentPath, let window else { return }
        let alert = NSAlert()
        alert.messageText = "新增資料夾"
        alert.informativeText = "輸入資料夾名稱。"
        alert.addButton(withTitle: "新增")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        let input = NSTextField(string: "未命名資料夾")
        input.frame = NSRect(x: 0, y: 0, width: 270, height: 24)
        input.setAccessibilityLabel("資料夾名稱")
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let name = input.stringValue
            Task { await browser.makeDirectory(named: name, in: directory) }
        }
        input.selectText(nil)
    }

    static func confirmDeletion(_ items: [RemoteItem], in browser: BrowserModel, window: NSWindow?) {
        guard !items.isEmpty, browser.canModifyFiles, let directory = browser.currentPath, let window,
              items.allSatisfy({ $0.path.parent == directory }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if items.count == 1, let name = items[0].name {
            alert.messageText = "要刪除「\(name.display)」嗎？"
        } else {
            alert.messageText = "要刪除 \(items.count) 個項目嗎？"
        }
        alert.informativeText = items.contains { $0.kind == .directory }
            ? "這會永久刪除「\(browser.alias)」上選取的資料夾及其中的所有內容。此操作無法復原。"
            : "這會永久刪除「\(browser.alias)」上選取的項目。此操作無法復原。"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        let delete = alert.addButton(withTitle: "刪除")
        delete.keyEquivalent = ""
        delete.hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            Task { await browser.deleteConfirmed(items, in: directory) }
        }
    }
}
