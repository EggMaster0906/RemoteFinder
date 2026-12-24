import AppKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// S2/S3：NSTableView 包裝，負責 QLPreviewPanel 連動與 file promise 拖出。
struct AppKitFileList: NSViewRepresentable {
    let model: SpikeModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = SpikeTableView()
        table.coordinator = context.coordinator
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.rowHeight = 22
        for (id, title, width) in [("name", "名稱", 280.0), ("size", "大小", 90.0), ("modified", "修改日期", 150.0), ("kind", "種類", 120.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        context.coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                             QLPreviewPanelDataSource, QLPreviewPanelDelegate, NSFilePromiseProviderDelegate {
        let model: SpikeModel
        weak var table: NSTableView?
        private var shownCount = -1
        private var shownFirstName: String?
        private let promiseQueue: OperationQueue = {
            let q = OperationQueue()
            q.name = "spike.file-promise"
            q.maxConcurrentOperationCount = 1
            return q
        }()
        private var previewItems: [Int: SpikePreviewItem] = [:]

        init(model: SpikeModel) { self.model = model }

        func reloadIfNeeded() {
            guard shownCount != model.items.count || shownFirstName != model.items.first?.name else { return }
            let start = Date()
            shownCount = model.items.count
            shownFirstName = model.items.first?.name
            previewItems = [:]
            table?.reloadData()
            model.note(String(format: "NSTableView reloadData %d 筆（%.3fs）", shownCount, Date().timeIntervalSince(start)))
        }

        // MARK: 資料來源

        func numberOfRows(in tableView: NSTableView) -> Int { model.items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn, model.items.indices.contains(row) else { return nil }
            let item = model.items[row]
            let id = column.identifier
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = id
                let text = NSTextField(labelWithString: "")
                text.lineBreakMode = .byTruncatingMiddle
                text.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(text)
                cell.textField = text
                var leading = text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4)
                if id.rawValue == "name" {
                    let icon = NSImageView()
                    icon.translatesAutoresizingMaskIntoConstraints = false
                    cell.addSubview(icon)
                    cell.imageView = icon
                    NSLayoutConstraint.activate([
                        icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                        icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                        icon.widthAnchor.constraint(equalToConstant: 16),
                        icon.heightAnchor.constraint(equalToConstant: 16),
                    ])
                    leading = text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4)
                }
                NSLayoutConstraint.activate([
                    leading,
                    text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            switch id.rawValue {
            case "name":
                cell.textField?.stringValue = item.name
                cell.imageView?.image = item.isFolder
                    ? NSWorkspace.shared.icon(for: .folder)
                    : NSWorkspace.shared.icon(for: UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
            case "size":
                cell.textField?.stringValue = item.isFolder ? "--" : item.size.formatted(.byteCount(style: .file))
            case "modified":
                cell.textField?.stringValue = item.modified.formatted(date: .numeric, time: .shortened)
            default:
                cell.textField?.stringValue = item.kindText
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            if let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil,
               panel.isVisible {
                panel.reloadData()
            }
        }

        // MARK: Quick Look

        var selectedItems: [FakeItem] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { model.items.indices.contains($0) ? model.items[$0] : nil }
        }

        func togglePreviewPanel() {
            guard let panel = QLPreviewPanel.shared() else { return }
            if panel.isVisible {
                panel.orderOut(nil)
            } else {
                panel.makeKeyAndOrderFront(nil)
            }
        }

        nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
            MainActor.assumeIsolated { selectedItems.count }
        }

        nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
            MainActor.assumeIsolated { previewItem(at: index) }
        }

        private func previewItem(at index: Int) -> SpikePreviewItem? {
            let items = selectedItems
            guard items.indices.contains(index) else { return nil }
            let item = items[index]
            let preview = previewItems[item.id] ?? SpikePreviewItem(title: item.name)
            previewItems[item.id] = preview
            if let url = model.readyURL(for: item) {
                preview.url = url
            } else {
                preview.url = model.usePlaceholderWhileLoading ? model.placeholderURL : nil
                model.note("QL 要求 \(item.name)：尚未就緒（\(model.usePlaceholderWhileLoading ? "顯示 placeholder" : "URL = nil")）")
                Task { @MainActor [weak self] in
                    guard let self, let url = try? await self.model.ensureLocal(item, reason: "Quick Look") else { return }
                    preview.url = url
                    guard let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil,
                          panel.isVisible, (panel.currentPreviewItem as? SpikePreviewItem) === preview else {
                        self.model.note("\(item.name) 就緒，但已不是目前預覽項目，不刷新")
                        return
                    }
                    panel.refreshCurrentPreviewItem()
                    self.model.note("\(item.name) 就緒 → refreshCurrentPreviewItem()")
                }
            }
            return preview
        }

        nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
            // QuickLookUI 未標註 @MainActor，但實際一律在主執行緒呼叫
            nonisolated(unsafe) let event = event
            return MainActor.assumeIsolated {
                // 面板開啟時把上下鍵轉給表格，讓選取移動、預覽跟著更新
                guard let table, let event, event.type == .keyDown,
                      [125, 126].contains(event.keyCode) else { return false }
                table.keyDown(with: event)
                return true
            }
        }

        nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
            MainActor.assumeIsolated {
                guard let table, let window = table.window, table.selectedRow >= 0 else { return .zero }
                let rowRect = table.frameOfCell(atColumn: 0, row: table.selectedRow)
                return window.convertToScreen(table.convert(rowRect, to: nil))
            }
        }

        // MARK: 拖出（file promise）

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard model.items.indices.contains(row) else { return nil }
            let item = model.items[row]
            let type = item.isFolder ? UTType.folder : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = item.id
            model.note("拖曳開始：\(item.name)（尚未下載）")
            return provider
        }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            nonisolated(unsafe) let provider = provider
            return MainActor.assumeIsolated {
                guard let id = provider.userInfo as? Int, let item = model.item(id: id) else { return "unknown" }
                return item.name
            }
        }

        nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            MainActor.assumeIsolated { promiseQueue }
        }

        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                             completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
            // 在 promiseQueue（背景）被呼叫：放開滑鼠後才觸發「下載」
            let id = provider.userInfo as? Int
            Task { @MainActor [model] in
                guard let id, let item = model.item(id: id) else {
                    completionHandler(CocoaError(.fileNoSuchFile))
                    return
                }
                model.note("Finder 要求寫入：\(url.path)")
                do {
                    let cached = try await model.ensureLocal(item, reason: "拖出")
                    try FileManager.default.copyItem(at: cached, to: url)
                    model.note("拖出完成：\(url.lastPathComponent)")
                    completionHandler(nil)
                } catch {
                    model.note("拖出失敗：\(error.localizedDescription)")
                    completionHandler(error)
                }
            }
        }
    }
}

/// 只在主執行緒存取（QLPreviewPanel 於主執行緒讀取 URL）
final class SpikePreviewItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let title: String
    nonisolated(unsafe) var url: URL?
    init(title: String) { self.title = title }
    var previewItemURL: URL? { url }
    var previewItemTitle: String? { url == nil ? "\(title)（載入中…）" : title }
}

final class SpikeTableView: NSTableView {
    weak var coordinator: AppKitFileList.Coordinator?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " {
            coordinator?.togglePreviewPanel()
            return
        }
        super.keyDown(with: event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // QuickLookUI 的這三個 NSResponder 方法在 SDK 中為 nonisolated，實際在主執行緒呼叫
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel?.dataSource = coordinator
            panel?.delegate = coordinator
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel?.dataSource = nil
            panel?.delegate = nil
        }
    }
}
