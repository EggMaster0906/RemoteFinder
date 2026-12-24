import AppKit
import Quartz
import RemoteKitCore
import RemoteKitSession
import RemoteKitTransfer
import SwiftUI
import UniformTypeIdentifiers

/// 檔案清單（F3）：依 ADR-15 以 `NSTableView` 包裝。選取由表格持有、寫回 `BrowserModel`（R4）。
/// 空白鍵 Quick Look（F6）、選取預取（F7）、雙擊開啟（F8）、拖出到 Finder 下載（F9）。
struct FileListTableView: NSViewRepresentable {
    let browser: BrowserModel
    let previews: PreviewController
    let transfers: TransferEngine
    let windowState: WindowState
    /// 選取預取只跟隨最前面的標籤頁；成為最前面時會重新更新
    let isFront: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileTableView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.intercellSpacing = NSSize(width: 6, height: 0)
        // 列高與圖示比照使用者調大後的 Finder 列表（圖示 32 pt），不另做尺寸切換
        table.rowSizeStyle = .custom
        table.rowHeight = FileCellView.rowHeight
        for column in Column.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.width = column.width
            tableColumn.minWidth = column.minWidth
            tableColumn.headerCell.alignment = column.alignment
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.sortColumn.rawValue, ascending: true)
            if column == .name { tableColumn.resizingMask = [.autoresizingMask, .userResizingMask] }
            table.addTableColumn(tableColumn)
        }
        // 欄寬、順序跨啟動保存
        table.autosaveName = "RemoteFinder.FileList"
        table.autosaveTableColumns = true
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        // App 內部拖曳（資料夾拖到側邊欄）與拖到 Finder（file promise 下載）
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.registerForDraggedTypes([.fileURL])
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true

        context.coordinator.table = table
        context.coordinator.windowState = windowState
        table.quickLook = context.coordinator.quickLook
        table.renameSelected = { [weak coordinator = context.coordinator] in coordinator?.renameSelection() ?? false }
        windowState.fileList = context.coordinator
        context.coordinator.quickLook.table = table
        context.coordinator.update(browser: browser, previews: previews, transfers: transfers)
        FirstResponder.request(table)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        windowState.fileList = context.coordinator
        context.coordinator.update(browser: browser, previews: previews, transfers: transfers)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.quickLook.panelDidClose()
    }

    // MARK: 欄位

    enum Column: String, CaseIterable {
        case name, modified, size, kind, permissions

        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }
        var title: String {
            switch self {
            case .name: "名稱"
            case .modified: "修改日期"
            case .size: "大小"
            case .kind: "種類"
            case .permissions: "權限"
            }
        }
        var width: CGFloat {
            switch self {
            case .name: 320
            case .modified: 190
            case .size: 80
            case .kind: 130
            case .permissions: 96
            }
        }
        var minWidth: CGFloat { self == .name ? 120 : 50 }
        var alignment: NSTextAlignment { self == .size ? .right : .left }
        var sortColumn: SortColumn {
            switch self {
            case .name: .name
            case .modified: .modified
            case .size: .size
            case .kind: .kind
            case .permissions: .permissions
            }
        }
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        weak var table: NSTableView?
        weak var windowState: WindowState?
        private var browser: BrowserModel?
        private var rows: [BrowserRow] = []
        private var shownVersion = -1
        private var shownAlias: String?
        private var shownPath: RemotePath?
        private var isApplyingSelection = false
        private let icons = IconCache()
        private var previews: PreviewController?
        private var dragOut: DragOutProvider?
        let quickLook = QuickLookCoordinator()

        private struct NameEdit {
            let item: RemoteItem
            let directory: RemotePath
            let field: NSTextField
        }
        private var nameEdit: NameEdit?
        var isRenaming: Bool { nameEdit != nil }

        func update(browser: BrowserModel, previews: PreviewController, transfers: TransferEngine) {
            self.browser = browser
            self.previews = previews
            if dragOut?.transfers !== transfers { dragOut = DragOutProvider(transfers: transfers) }
            quickLook.browser = browser
            quickLook.previews = previews
            quickLook.rows = { [weak self] in self?.rows ?? [] }
            if browser.onOpenFile == nil {
                browser.onOpenFile = { [weak browser] row in
                    guard let browser else { return }
                    FileOpener.open(row, in: browser, previews: previews)
                }
            }
            guard let table else { return }
            // Windows 主機不顯示權限欄（F3）
            table.tableColumn(withIdentifier: Column.permissions.identifier)?.isHidden = browser.platform == .windows
            syncSortDescriptors(browser.sortOrder)
            if browser.contentVersion != shownVersion || browser.alias != shownAlias {
                let pathChanged = browser.currentPath != shownPath || browser.alias != shownAlias
                if nameEdit != nil { finishRename(commit: false) }
                shownVersion = browser.contentVersion
                shownAlias = browser.alias
                shownPath = browser.currentPath
                rows = browser.rows
                // reloadData 可能觸發選取變更通知；此時不回寫模型（避免在 SwiftUI 更新期間修改狀態）
                isApplyingSelection = true
                table.reloadData()
                isApplyingSelection = false
                applySelection(browser.selection, scroll: pathChanged)
                if pathChanged, browser.selection.isEmpty, !rows.isEmpty { table.scrollRowToVisible(0) }
                quickLook.contentDidReload()
            } else if Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil }) != browser.selection {
                applySelection(browser.selection, scroll: false)
                quickLook.selectionDidChange()
            }
            prefetchSelection()
        }

        private func prefetchSelection() {
            guard let browser, windowState?.isFront == true else { return }
            previews?.selectionChanged(browser.selectedRows, in: browser)
        }

        private func applySelection(_ selection: Set<BrowserRow.ID>, scroll: Bool) {
            guard let table else { return }
            isApplyingSelection = true
            defer { isApplyingSelection = false }
            let indexes = selection.isEmpty ? IndexSet() : IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
            if scroll, let first = indexes.first { table.scrollRowToVisible(first) }
        }

        private func syncSortDescriptors(_ order: BrowserSortOrder) {
            guard let table else { return }
            let descriptor = NSSortDescriptor(key: order.column.rawValue, ascending: order.ascending)
            if table.sortDescriptors.first != descriptor {
                table.sortDescriptors = [descriptor]
            }
        }

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard rows.indices.contains(row), let browser else { return }
            // ⌘ 加雙擊：在新標籤頁中打開資料夾（同 Finder）
            var openDirectory: ((RemotePath) -> Void)?
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                openDirectory = { [weak windowState, alias = browser.alias] in windowState?.openInNewTabs([$0], on: alias) }
            }
            if !browser.open(rows[row], openDirectory: openDirectory) { NSSound.beep() }
        }

        // MARK: 拖曳：到 Finder 下載（F9）、資料夾到側邊欄（F19）

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard rows.indices.contains(row), rows[row].isEnabled, let item = rows[row].item, let browser,
                  browser.sessionState.isConnected else { return nil }
            return dragOut?.provider(for: DraggedRemoteItem(alias: browser.alias, item: item, session: browser.session))
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                       forRowIndexes rowIndexes: IndexSet) {
            guard let browser else { return }
            let paths = rowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].item : nil }
                .filter { $0.kind == .directory }.map(\.path)
            SidebarDrag.current = (browser.alias, paths)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                       operation: NSDragOperation) {
            SidebarDrag.current = nil
        }

        // MARK: 從 Finder 拖入上傳

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard let (directory, _) = uploadTarget(info, row: row, operation: operation) else { return [] }
            if operation != .on || !rows.indices.contains(row) || rows[row].item?.path != directory {
                tableView.setDropRow(-1, dropOperation: .on)
            }
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation operation: NSTableView.DropOperation) -> Bool {
            guard let (directory, files) = uploadTarget(info, row: row, operation: operation),
                  let browser, let windowState, let transfers = dragOut?.transfers else { return false }
            UploadDrop.enqueue(files, into: directory, browser: browser, hosts: windowState.tab.hosts, transfers: transfers,
                               coordinator: windowState.coordinator)
            return true
        }

        private func uploadTarget(_ info: any NSDraggingInfo, row: Int,
                                  operation: NSTableView.DropOperation) -> (RemotePath, [URL])? {
            guard info.draggingSource == nil, let browser, browser.sessionState.isConnected,
                  let current = browser.currentPath, current == shownPath,
                  let files = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                      options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty else { return nil }
            let item = operation == .on && rows.indices.contains(row) ? rows[row].item : nil
            let target = item?.kind == .directory ? item?.path ?? current : current
            guard (try? RemoteFileOperations.validateDirectory(target)) != nil else { return nil }
            return (target, files)
        }

        // MARK: 行內重新命名

        @discardableResult
        func renameSelection(in expectedBrowser: BrowserModel? = nil) -> Bool {
            guard let browser, expectedBrowser == nil || expectedBrowser === browser else { return false }
            let selected = browser.selectedRows
            guard selected.count == 1, let item = selected.first?.item else { return false }
            return beginRename(item)
        }

        private func beginRename(_ item: RemoteItem) -> Bool {
            guard nameEdit == nil, let table, let window = table.window, let browser, browser.canModifyFiles,
                  let directory = browser.currentPath, directory == shownPath, directory == item.path.parent,
                  let row = rows.firstIndex(where: { $0.item?.path == item.path }) else { return false }
            let column = table.column(withIdentifier: Column.name.identifier)
            guard column >= 0 else { return false }
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? FileCellView,
                  let field = cell.textField else { return false }
            nameEdit = NameEdit(item: item, directory: directory, field: field)
            field.delegate = self
            field.isEditable = true
            field.isSelectable = true
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.textColor = .textColor
            guard window.makeFirstResponder(field) else {
                finishRename(commit: false)
                return false
            }
            field.selectText(nil)
            let ext = rows[row].fileExtension
            if item.kind == .file, let editor = field.currentEditor(), !ext.isEmpty {
                let length = (field.stringValue as NSString).length - (ext as NSString).length - 1
                if length > 0 { editor.selectedRange = NSRange(location: 0, length: length) }
            }
            return true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField, nameEdit?.field === field else { return }
            finishRename(commit: true, focusTable: false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let edit = nameEdit, edit.field === control else { return false }
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                finishRename(commit: false)
            case #selector(NSResponder.insertNewline(_:)):
                finishRename(commit: true)
            default:
                return false
            }
            return true
        }

        private func finishRename(commit: Bool, focusTable: Bool = true) {
            guard let edit = nameEdit else { return }
            nameEdit = nil
            let field = edit.field
            let input = field.currentEditor()?.string ?? field.stringValue
            let original = edit.item.name?.display ?? ""
            field.delegate = nil
            if focusTable { table?.window?.makeFirstResponder(table) }
            field.isEditable = false
            field.isSelectable = false
            field.drawsBackground = false
            field.textColor = .labelColor
            field.stringValue = original
            guard commit, Data(input.utf8) != Data(original.utf8), let browser else { return }
            Task { await browser.rename(edit.item, to: input, in: edit.directory) }
        }

        // MARK: 右鍵選單

        /// 右鍵的對象：點在選取範圍內時為整個選取，否則為點到的那一列（同 Finder）
        private func menuTargets(_ table: NSTableView) -> [BrowserRow] {
            let clicked = table.clickedRow
            guard rows.indices.contains(clicked) else { return [] }
            if table.selectedRowIndexes.contains(clicked) {
                return table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            }
            return [rows[clicked]]
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let browser else { return }
            let targets = menuTargets(table).filter(\.isEnabled)
            if targets.count == 1 {
                menu.addItem(MenuAction.item("打開") { [weak browser] in
                    guard let browser, !browser.open(targets[0]) else { return }
                    NSSound.beep()
                })
            }
            if !targets.isEmpty, targets.allSatisfy(\.isDirectory) {
                let paths = targets.compactMap { $0.item?.path }
                menu.addItem(MenuAction.item("在新標籤頁中打開") { [weak windowState, alias = browser.alias] in
                    windowState?.openInNewTabs(paths, on: alias)
                })
            }
            let folders = targets.isEmpty ? (browser.currentPath.map { [$0] } ?? [])
                : targets.compactMap { $0.item?.kind == .directory ? $0.item?.path : nil }
            let downloadable = Downloader.downloadable(targets)
            if !downloadable.isEmpty, browser.sessionState.isConnected, let dragOut {
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                menu.addItem(MenuAction.item("下載") { [weak browser] in
                    guard let browser else { return }
                    Downloader.download(downloadable, from: browser, transfers: dragOut.transfers)
                })
            }
            if browser.canModifyFiles {
                let editable = RemoteEditActions.items(in: menuTargets(table))
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                menu.addItem(MenuAction.item("新增資料夾…") { [weak browser, weak table] in
                    guard let browser else { return }
                    RemoteEditActions.newFolder(in: browser, window: table?.window)
                })
                if editable.count == 1, let item = editable.first {
                    menu.addItem(MenuAction.item("重新命名") { [weak self] in
                        if self?.beginRename(item) != true { NSSound.beep() }
                    })
                }
                if !editable.isEmpty {
                    menu.addItem(MenuAction.item("刪除…") { [weak browser, weak table] in
                        guard let browser else { return }
                        RemoteEditActions.confirmDeletion(editable, in: browser, window: table?.window)
                    })
                }
            }
            if !folders.isEmpty, targets.allSatisfy(\.isDirectory) {
                if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                menu.addItem(MenuAction.item("加入側邊欄") { [weak browser] in browser?.addToSidebar(folders) })
            }
            let contextRows = menuTargets(table)
            let path = RemotePathActions.copyTarget(contextRows, current: browser.currentPath)
            let terminalPath = RemotePathActions.terminalTarget(contextRows, current: browser.currentPath)
            let hasCopy = path?.clipboardString() != nil
            let hasTerminal = browser.sessionState.isConnected && terminalPath?.clipboardString() != nil
            if (hasCopy || hasTerminal), menu.numberOfItems > 0 { menu.addItem(.separator()) }
            if hasCopy {
                let alias = browser.alias
                menu.addItem(MenuAction.item("複製遠端路徑") { RemotePathActions.copy(path, alias: alias) })
                menu.addItem(MenuAction.item("複製純路徑") { RemotePathActions.copy(path) })
            }
            if hasTerminal {
                menu.addItem(MenuAction.item("在此開啟終端機") { [weak browser] in
                    guard let browser else { return }
                    RemotePathActions.openTerminal(at: terminalPath, browser: browser)
                })
            }
        }

        // MARK: 資料來源

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let column = SortColumn(rawValue: key) else { return }
            let order = BrowserSortOrder(column, ascending: descriptor.ascending)
            if browser?.sortOrder != order { browser?.sortOrder = order }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let table, let browser else { return }
            browser.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            prefetchSelection()
            quickLook.selectionDidChange()
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            guard tableColumn?.identifier == Column.name.identifier, rows.indices.contains(row) else { return nil }
            return rows[row].displayName
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
                  rows.indices.contains(row) else { return nil }
            let data = rows[row]
            let cell = (tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? FileCellView)
                ?? FileCellView(column: column)
            cell.textField?.stringValue = text(for: data, column: column)
            cell.textField?.textColor = data.isEnabled ? (column == .name ? .labelColor : .secondaryLabelColor) : .tertiaryLabelColor
            if column == .name {
                cell.imageView?.image = icons.icon(for: data)
                cell.imageView?.alphaValue = data.isEnabled ? 1 : 0.4
                cell.toolTip = data.isEnabled ? nil : "檔名不是 UTF-8 編碼，暫時無法操作"
            }
            return cell
        }

        private func text(for row: BrowserRow, column: Column) -> String {
            switch column {
            case .name:
                return row.displayName
            case .modified:
                return row.item?.modified.map { Self.dateFormatter.string(from: $0) } ?? "--"
            case .size:
                guard let item = row.item, item.kind != .directory, let size = item.size else { return "--" }
                return size.formatted(.byteCount(style: .file))
            case .kind:
                return Self.kindDescription(row)
            case .permissions:
                return row.item?.permissionString ?? "--"
            }
        }

        /// 同 Finder：今天／昨天以相對日期表示，其餘依系統地區格式
        static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true
            return formatter
        }()

        static func kindDescription(_ row: BrowserRow) -> String {
            guard let item = row.item else { return "--" }
            switch item.kind {
            case .directory: return "檔案夾"
            case .symlink: return "符號連結"
            case .other: return "其他"
            case .file:
                let ext = row.fileExtension
                guard !ext.isEmpty else { return "文件" }
                return UTType(filenameExtension: ext)?.localizedDescription ?? "\(ext.uppercased()) 文件"
            }
        }
    }
}

/// 名稱欄附圖示；其他欄只有文字。名稱過長時在中間截斷，保留開頭與副檔名（HIG：lists-and-tables.md › Content）
final class FileCellView: NSTableCellView {
    static let rowHeight: CGFloat = 36
    static let iconSize: CGFloat = 32

    init(column: FileListTableView.Column) {
        super.init(frame: .zero)
        identifier = column.identifier
        let text = NSTextField(labelWithString: "")
        text.translatesAutoresizingMaskIntoConstraints = false
        text.lineBreakMode = column == .name ? .byTruncatingMiddle : .byTruncatingTail
        text.alignment = column.alignment
        if column != .name, column != .kind {
            text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        if column == .permissions {
            text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .regular)
        }
        addSubview(text)
        textField = text
        var leading = text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        if column == .name {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
                icon.heightAnchor.constraint(equalToConstant: Self.iconSize),
            ])
            leading = text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6)
        }
        NSLayoutConstraint.activate([
            leading,
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 依副檔名快取系統圖示（10,000 筆時避免重複查詢）
final class IconCache {
    private var byExtension: [String: NSImage] = [:]
    private lazy var folder = NSWorkspace.shared.icon(for: .folder)
    private lazy var symlink = NSWorkspace.shared.icon(for: .symbolicLink)
    private lazy var generic = NSWorkspace.shared.icon(for: .data)

    func icon(for row: BrowserRow) -> NSImage {
        switch row.item?.kind {
        case .directory: return folder
        case .symlink: return symlink
        case .other, nil: return generic
        case .file:
            let ext = row.fileExtension
            guard !ext.isEmpty else { return generic }
            if let cached = byExtension[ext] { return cached }
            let image = UTType(filenameExtension: ext).map { NSWorkspace.shared.icon(for: $0) } ?? generic
            byExtension[ext] = image
            return image
        }
    }
}

/// 檔案清單：空白鍵開關 Quick Look，並在 responder chain 上提供面板的資料來源
final class FileTableView: NSTableView {
    weak var quickLook: QuickLookCoordinator?
    var renameSelected: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            quickLook?.togglePanel()
            return
        }
        if ["\r", "\u{3}"].contains(event.charactersIgnoringModifiers ?? ""),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           renameSelected?() == true { return }
        super.keyDown(with: event)
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // QuickLookUI 的這兩個 NSResponder 方法在 SDK 中為 nonisolated，實際在主執行緒呼叫
    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel?.dataSource = quickLook
            panel?.delegate = quickLook
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel?.dataSource = nil
            panel?.delegate = nil
            quickLook?.panelDidClose()
        }
    }
}

/// 以閉包執行的選單項目（右鍵選單用）
final class MenuAction: NSObject {
    private let handler: () -> Void
    private init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc private func run() { handler() }

    static func item(_ title: String, _ handler: @escaping () -> Void) -> NSMenuItem {
        let action = MenuAction(handler)
        let item = NSMenuItem(title: title, action: #selector(run), keyEquivalent: "")
        item.target = action
        item.representedObject = action
        return item
    }
}

/// 雙擊或 ⌘↓ 開啟檔案（F8）：下載至快取（唯讀）後交給預設 App
enum FileOpener {
    static func open(_ row: BrowserRow, in browser: BrowserModel, previews: PreviewController) {
        Task {
            do {
                let url = try await previews.localCopy(of: row, in: browser)
                _ = try await NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
            } catch {
                browser.showError(error)
            }
        }
    }
}

/// 表格建立後成為第一回應者，讓鍵盤操作（上下鍵、輸入檔名跳轉）立即可用
enum FirstResponder {
    static func request(_ view: NSView) {
        Task { @MainActor in
            view.window?.makeFirstResponder(view)
        }
    }
}
