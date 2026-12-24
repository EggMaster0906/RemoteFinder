import AppKit
import Quartz
import RemoteKitSession
import RemoteKitTransfer

/// Quick Look 面板（F6、ADR-15）：資料來源是表格目前選取的檔案。
///
/// - 空白鍵開關面板；面板開啟時上下鍵移動表格選取，預覽跟著切換
/// - 本機副本未就緒時顯示「載入中」，下載完成且仍是目前項目時 `refreshCurrentPreviewItem()`
/// - 之前預覽過的檔案先顯示既有副本，背景驗證後若有新版再更新
final class QuickLookCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var table: NSTableView?
    var browser: BrowserModel?
    var previews: PreviewController?
    /// 表格目前的列（由 `FileListTableView.Coordinator` 提供）
    var rows: () -> [BrowserRow] = { [] }

    private var items: [BrowserRow.ID: RemotePreviewItem] = [:]
    private var loads: [BrowserRow.ID: Task<Void, Never>] = [:]

    private var panelIfVisible: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return nil }
        return panel
    }

    /// 選取中可預覽的列（資料夾與無法解碼的名稱除外）
    private var previewRows: [BrowserRow] {
        guard let table else { return [] }
        let all = rows()
        return table.selectedRowIndexes.compactMap { all.indices.contains($0) ? all[$0] : nil }
            .filter(PreviewController.isPreviewable)
    }

    // MARK: 表格通知

    func togglePanel() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else if previewRows.isEmpty {
            NSSound.beep()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func selectionDidChange() {
        let selected = Set(previewRows.map(\.id))
        for id in items.keys where !selected.contains(id) { items[id] = nil }
        for (id, task) in loads where !selected.contains(id) {
            // 選取移開：放棄等待（若沒有其他等待者，下載也會取消）
            task.cancel()
            loads[id] = nil
        }
        panelIfVisible?.reloadData()
    }

    /// 資料夾內容重新載入（導航、重新整理）：舊項目全部作廢
    func contentDidReload() {
        panelDidClose()
        panelIfVisible?.reloadData()
    }

    /// 面板關閉：下次開啟時重新驗證遠端版本
    func panelDidClose() {
        for task in loads.values { task.cancel() }
        loads.removeAll()
        items.removeAll()
    }

    deinit {
        for task in loads.values { task.cancel() }
    }

    // MARK: QLPreviewPanelDataSource

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        // QuickLookUI 未標註 @MainActor，但一律在主執行緒呼叫
        MainActor.assumeIsolated { previewRows.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { item(at: index) }
    }

    private func item(at index: Int) -> RemotePreviewItem? {
        let rows = previewRows
        guard rows.indices.contains(index), let browser, let previews else { return nil }
        let row = rows[index]
        if let existing = items[row.id] { return existing }
        let item = RemotePreviewItem(title: row.displayName)
        item.url = previews.knownCopy(of: row, in: browser)
        items[row.id] = item
        load(row, into: item, browser: browser, previews: previews)
        return item
    }

    private func load(_ row: BrowserRow, into item: RemotePreviewItem, browser: BrowserModel, previews: PreviewController) {
        let shownFile = item.url.flatMap(Self.fileNumber)
        loads[row.id] = Task { [weak self] in
            do {
                let url = try await previews.localCopy(of: row, in: browser)
                guard !Task.isCancelled else { return }
                item.url = url
                item.failure = nil
                // 先前顯示的是舊副本，且快取換成新版時才需要刷新
                if shownFile == nil || Self.fileNumber(url) != shownFile { self?.refreshIfCurrent(item) }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                item.failure = error.localizedDescription
                self?.refreshIfCurrent(item)
            }
            self?.loads[row.id] = nil
        }
    }

    private func refreshIfCurrent(_ item: RemotePreviewItem) {
        guard let panel = panelIfVisible, (panel.currentPreviewItem as? RemotePreviewItem) === item else { return }
        panel.refreshCurrentPreviewItem()
    }

    /// 快取換新版時是新檔案（新的 inode）
    private static func fileNumber(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.intValue
    }

    // MARK: QLPreviewPanelDelegate

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        nonisolated(unsafe) let event = event
        return MainActor.assumeIsolated {
            // 面板開啟時把上下鍵轉給表格：選取移動、預覽跟著更新
            guard let table, let event, event.type == .keyDown,
                  [125, 126].contains(event.keyCode) else { return false }
            table.keyDown(with: event)
            return true
        }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        nonisolated(unsafe) let item = item
        return MainActor.assumeIsolated {
            guard let table, let window = table.window,
                  let id = items.first(where: { $0.value === (item as? RemotePreviewItem) })?.key,
                  let row = rows().firstIndex(where: { $0.id == id }) else { return .zero }
            let rect = table.frameOfCell(atColumn: 0, row: row)
            guard table.visibleRect.intersects(rect) else { return .zero }
            return window.convertToScreen(table.convert(rect, to: nil))
        }
    }
}

/// Quick Look 的一個項目。`url` 為 nil 時面板顯示載入中。只在主執行緒存取。
nonisolated final class RemotePreviewItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let title: String
    nonisolated(unsafe) var url: URL?
    nonisolated(unsafe) var failure: String?

    init(title: String) { self.title = title }

    var previewItemURL: URL! { url }

    var previewItemTitle: String! {
        if let failure { return "\(title)（\(failure)）" }
        return url == nil ? "\(title)（載入中…）" : title
    }
}
