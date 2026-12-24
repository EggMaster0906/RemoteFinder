import Foundation
import Observation
import RemoteKitCore
import RemoteKitSSH

/// 非阻斷的提示（F11）：顯示在清單上方，不打斷操作
public struct BrowserBanner: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// 操作失敗（權限不足、路徑不存在…）
        case error
        /// 連線中斷、自動重連中
        case reconnecting(attempt: Int)
    }

    public let id = UUID()
    public let kind: Kind
    public let message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    public static func == (a: Self, b: Self) -> Bool { a.kind == b.kind && a.message == b.message }
}

/// 一個標籤頁中一台主機的瀏覽狀態（F3、F4、F5、F11）。UI 只負責呈現與轉送操作。
@MainActor
@Observable
public final class BrowserModel {
    public let alias: String
    @ObservationIgnored public let session: HostSession

    public private(set) var sessionState: SessionState = .disconnected
    public private(set) var platform: HostPlatform
    public private(set) var homePath: RemotePath?
    /// 目前顯示的資料夾；首次列出成功前為 nil
    public private(set) var currentPath: RemotePath?
    /// 已排序、過濾的列
    public private(set) var rows: [BrowserRow] = []
    /// 目前資料夾的全部項目數（含隱藏檔）
    public private(set) var totalCount = 0
    public private(set) var isLoading = false
    public private(set) var isMutatingFiles = false
    public private(set) var banner: BrowserBanner?
    public private(set) var history = NavigationHistory()
    /// Windows 主機可切換的磁碟（F5）
    public private(set) var drives: [RemoteName] = []
    /// 每次列表內容更新（含重新整理）遞增，讓 UI 知道要重新載入表格
    public private(set) var contentVersion = 0

    /// 表格的選取（由 AppKit 表格寫入；導航後由模型調整）
    public var selection: Set<BrowserRow.ID> = []

    public var selectedRows: [BrowserRow] {
        let selection = selection
        return selection.isEmpty ? [] : rows.filter { selection.contains($0.id) }
    }

    public var showHidden = false {
        didSet { if oldValue != showHidden { rearrange() } }
    }

    public var sortOrder: BrowserSortOrder = .default {
        didSet { if oldValue != sortOrder { rearrange() } }
    }

    /// 開啟檔案（非資料夾）的處理者；App 設定為「下載至快取並以預設 App 開啟」（F8）
    @ObservationIgnored public var onOpenFile: ((BrowserRow) -> Void)?
    /// 檔案操作（F14–F16）變更資料夾內容後呼叫；用來同步其他標籤頁（F20）
    @ObservationIgnored public var onFilesChanged: ((RemotePath) -> Void)?
    /// 「加入側邊欄」的處理者（F19）
    @ObservationIgnored public var onAddToSidebar: ((RemotePath) -> Void)?
    /// 從側邊欄點選、尚未連線時要前往的資料夾
    @ObservationIgnored private var pendingPath: RemotePath?

    @ObservationIgnored private var loadedRows: [BrowserRow] = []
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// 正在讀取的資料夾；沒有讀取中的資料夾時為 nil
    @ObservationIgnored private var loadingPath: RemotePath?
    @ObservationIgnored private(set) var linkOpenTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0

    static let log = RemoteKitLog.logger("Browser")

    public init(alias: String, session: HostSession, knownPlatform: HostPlatform = .unknown) {
        self.alias = alias
        self.session = session
        self.platform = knownPlatform
    }

    deinit {
        observer?.cancel()
        loadTask?.cancel()
        linkOpenTask?.cancel()
    }

    // MARK: 連線

    /// 開始觀察連線狀態（可重複呼叫）
    public func start() {
        guard observer == nil else { return }
        let session = session
        observer = Task { [weak self] in
            let stream = await session.states()
            for await state in stream {
                guard let self else { return }
                self.apply(state)
            }
        }
    }

    public func stop() {
        observer?.cancel()
        observer = nil
        loadTask?.cancel()
        linkOpenTask?.cancel()
    }

    /// 尚未連線或連線失敗時連線；其他狀態不動作
    public func connect() {
        start()
        let session = session
        Task { await session.connect() }
    }

    public func disconnect() {
        let session = session
        Task { await session.disconnect() }
    }

    /// 使用者確認指紋
    public func trust(_ challenge: HostKeyChallenge) async {
        do {
            try await session.trust(challenge)
        } catch {
            banner = BrowserBanner(kind: .error, message: error.localizedDescription)
        }
    }

    func apply(_ state: SessionState) {
        let previous = sessionState
        sessionState = state
        switch state {
        case let .connected(home):
            if case .reconnecting = banner?.kind { banner = nil }
            platform = home.platform
            homePath = home
            if let pending = pendingPath {
                // 從側邊欄點選的資料夾；不存在時退回家目錄（首次連線）或停在原處
                pendingPath = nil
                var h = currentPath == nil ? NavigationHistory() : history
                h.visit(pending)
                load(pending, history: h, fallback: currentPath == nil ? home : nil)
            } else if let current = currentPath {
                // 重連成功：回到原路徑並重新整理（§3.4）
                if previous != state { load(current, history: history) }
            } else {
                var h = NavigationHistory()
                h.visit(home)
                load(home, history: h)
            }
            if home.platform == .windows { loadDrives(current: home) }
        case let .reconnecting(attempt):
            linkOpenTask?.cancel()
            banner = BrowserBanner(kind: .reconnecting(attempt: attempt),
                                   message: "連線中斷，正在重新連線（第 \(attempt) 次）…")
        case .failed, .disconnected, .awaitingTrust:
            cancelLoad()
            if case .reconnecting = banner?.kind { banner = nil }
        case .connecting:
            break
        }
    }

    // MARK: 導航（F4）

    public var canGoBack: Bool { history.canGoBack && sessionState.isConnected }
    public var canGoForward: Bool { history.canGoForward && sessionState.isConnected }
    public var canGoUp: Bool { currentPath?.parent != nil && sessionState.isConnected }

    public func open(_ path: RemotePath) {
        var h = history
        h.visit(path)
        load(path, history: h)
    }

    /// 側邊欄點選資料夾（F19）：已連線就前往；否則先連線，成功後前往
    public func navigate(to path: RemotePath) {
        if sessionState.isConnected {
            open(path)
        } else {
            pendingPath = path
            connect()
        }
    }

    // MARK: 側邊欄（F19）

    /// 「加入側邊欄」的對象：選取中的資料夾；沒有選取時為目前資料夾（同 Finder）
    public var sidebarCandidates: [RemotePath] {
        let selected = selectedRows.compactMap { $0.item?.kind == .directory ? $0.item?.path : nil }
        if !selection.isEmpty { return selected }
        return currentPath.map { [$0] } ?? []
    }

    public func addToSidebar(_ paths: [RemotePath]) {
        for path in paths { onAddToSidebar?(path) }
    }

    /// 雙擊或 ⌘↓。資料夾直接進入；檔案交給 `onOpenFile`；symlink 先 stat 判斷指向資料夾或檔案。回傳是否已處理。
    /// - Parameter openDirectory: 取代「直接進入」的處理方式，例如在新標籤頁中打開
    @discardableResult
    public func open(_ row: BrowserRow, openDirectory: ((RemotePath) -> Void)? = nil) -> Bool {
        let openDirectory = openDirectory ?? { [weak self] in self?.open($0) }
        guard let item = row.item else { return false }
        linkOpenTask?.cancel()
        switch item.kind {
        case .directory:
            openDirectory(item.path)
            return true
        case .symlink:
            let path = item.path
            let session = session
            linkOpenTask = Task { [weak self] in
                do {
                    let target = try await session.withTransport { try await $0.stat(path) }
                    guard !Task.isCancelled, let self else { return }
                    self.linkOpenTask = nil
                    if target.kind == .directory {
                        openDirectory(path)
                    } else {
                        self.onOpenFile?(row)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.linkOpenTask = nil
                    self?.showError(error)
                }
            }
            return true
        case .file:
            guard let onOpenFile else { return false }
            onOpenFile(row)
            return true
        case .other:
            return false
        }
    }

    public func goBack() {
        var h = history
        guard let target = h.goBack() else { return }
        load(target, history: h)
    }

    public func goForward() {
        var h = history
        guard let target = h.goForward() else { return }
        load(target, history: h)
    }

    public func goUp() {
        guard let parent = currentPath?.parent else { return }
        open(parent)
    }

    public func goHome() {
        guard let homePath else { return }
        open(homePath)
    }

    public func refresh() {
        guard let currentPath else { return }
        load(currentPath, history: history)
    }

    /// 資料夾內容已變更時重新整理。正在前往其他資料夾時不動作，避免取消該次導航
    public func refresh(ifShowing directory: RemotePath) {
        guard sessionState.isConnected, currentPath == directory,
              loadingPath == nil || loadingPath == directory else { return }
        refresh()
    }

    /// ⌘⇧G「前往資料夾」：解析失敗時拋出 `RemotePathError`，由對話框顯示；`~` 代表家目錄
    public func go(toUserInput input: String) throws {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~", let homePath {
            open(homePath)
            return
        }
        open(try RemotePath(userInput: trimmed, platform: platform))
    }

    /// 由根目錄到目前資料夾的每一層（麵包屑）
    public var breadcrumbs: [RemotePath] {
        guard let currentPath else { return [] }
        return (0...currentPath.components.count).map {
            RemotePath(platform: currentPath.platform, components: Array(currentPath.components.prefix($0)))
        }
    }

    // MARK: Windows 磁碟（F5）

    /// 目前所在的磁碟（例如 `C:`）
    public var currentDrive: RemoteName? { currentPath?.windowsDrive }

    /// 切換到指定磁碟；接受 `D`、`D:`、`d:\`。格式錯誤時拋出 `RemotePathError.invalidWindowsDrive`
    public func switchDrive(_ input: String) throws {
        let drive = try Self.driveName(from: input)
        open(RemotePath(platform: .windows, components: [drive]))
    }

    static func driveName(from input: String) throws -> RemoteName {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        while s.hasSuffix("\\") || s.hasSuffix("/") { s.removeLast() }
        if s.count == 1 { s += ":" }
        guard let name = RemoteName(s), RemotePath.isDriveName(name) else {
            throw RemotePathError.invalidWindowsDrive(input)
        }
        return name
    }

    private func loadDrives(current: RemotePath) {
        let root = RemotePath.root(.windows)
        let session = session
        Task { [weak self] in
            let entries = try? await session.withTransport { try await $0.listDirectory(root) }
            guard let self else { return }
            var names = Set<RemoteName>()
            for case let .item(item) in entries ?? [] {
                if let name = item.name, RemotePath.isDriveName(name) { names.insert(name) }
            }
            if let drive = current.windowsDrive { names.insert(drive) }
            self.drives = names.sorted { $0.display < $1.display }
        }
    }

    // MARK: 檔案操作（F14–F16）

    public var canModifyFiles: Bool {
        guard sessionState.isConnected, !isMutatingFiles, let currentPath else { return false }
        return (try? RemoteFileOperations.validateDirectory(currentPath)) != nil
    }

    public func makeDirectory(named input: String, in directory: RemotePath) async {
        await mutateFiles(in: directory) { transport, location in
            let name = try RemoteFileOperations.name(input, on: location.platform)
            let target = location.appending(name)
            guard try await RemoteFileOperations.entry(at: target, using: transport) == nil else {
                throw RemoteFileOperationError.alreadyExists(target.displayString)
            }
            try await transport.makeDirectory(target)
            return directory.appending(name)
        }
    }

    public func rename(_ item: RemoteItem, to input: String, in directory: RemotePath) async {
        await mutateFiles(in: directory) { transport, location in
            guard item.path.parent == directory else { throw RemoteFileOperationError.changed(item.path.displayString) }
            let name = try RemoteFileOperations.name(input, on: location.platform)
            let current = try await RemoteFileOperations.currentItem(item, under: location, using: transport)
            try await RemoteFileOperations.rename(current, to: name, using: transport)
            return directory.appending(name)
        }
    }

    /// 僅在使用者確認刪除指定項目後呼叫。
    public func deleteConfirmed(_ items: [RemoteItem], in directory: RemotePath) async {
        guard !items.isEmpty else { return }
        await mutateFiles(in: directory) { transport, location in
            var plan: [RemoteItem] = []
            for item in items {
                guard item.path.parent == directory else { throw RemoteFileOperationError.changed(item.path.displayString) }
                let current = try await RemoteFileOperations.currentItem(item, under: location, using: transport)
                plan += try await RemoteFileOperations.deletionPlan(for: current, using: transport)
            }
            try await RemoteFileOperations.remove(plan, using: transport)
            return nil
        }
    }

    private func mutateFiles(in directory: RemotePath, operation: @Sendable
                             (any SFTPTransport, RemotePath) async throws -> RemotePath?) async {
        guard !isMutatingFiles else {
            showError(RemoteFileOperationError.operationInProgress)
            return
        }
        isMutatingFiles = true
        defer { isMutatingFiles = false }
        do {
            let selected = try await session.withTransport { transport in
                let location = try await RemoteFileOperations.location(directory, using: transport)
                return try await operation(transport, location)
            }
            if currentPath == directory {
                if let selected { load(directory, history: history, selecting: .path(selected)) }
                else { refresh() }
            }
            onFilesChanged?(directory)
        } catch {
            // 批次刪除可能已完成部分項目，刷新清單時保留原始錯誤。
            if currentPath == directory, sessionState.isConnected { load(directory, history: history, keepsBanner: true) }
            onFilesChanged?(directory)
            showError(error)
        }
    }

    // MARK: 錯誤（F11）

    public func dismissBanner() { banner = nil }

    public func showError(_ error: any Error) {
        Self.log.error("\(self.alias, privacy: .public)：\(error.localizedDescription, privacy: .public)")
        banner = BrowserBanner(kind: .error, message: error.localizedDescription)
    }

    // MARK: 列表

    /// 列出資料夾；成功才更新目前位置與歷史，失敗時保留原本的內容並顯示提示
    /// - Parameters:
    ///   - fallback: 失敗時改為前往的位置（側邊欄點選的資料夾不存在時退回家目錄）
    ///   - keepsBanner: 成功後保留目前的錯誤提示（退回時讓使用者知道原因）
    func load(_ path: RemotePath, history newHistory: NavigationHistory, fallback: RemotePath? = nil,
              keepsBanner: Bool = false, selecting selectionAfterLoad: BrowserRow.ID? = nil) {
        linkOpenTask?.cancel()
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        isLoading = true
        loadingPath = path
        let session = session
        loadTask = Task { [weak self] in
            do {
                let entries = try await session.withTransport { try await $0.listDirectory(path) }
                guard let self, generation == self.loadGeneration else { return }
                self.finishLoad(path, entries: entries, history: newHistory, keepsBanner: keepsBanner, selecting: selectionAfterLoad)
            } catch {
                guard let self, generation == self.loadGeneration else { return }
                self.isLoading = false
                self.loadingPath = nil
                self.showError(error)
                if let fallback {
                    var h = NavigationHistory()
                    h.visit(fallback)
                    self.load(fallback, history: h, keepsBanner: true)
                }
            }
        }
    }

    private func cancelLoad() {
        linkOpenTask?.cancel()
        loadGeneration += 1
        loadTask?.cancel()
        isLoading = false
        loadingPath = nil
    }

    private func finishLoad(_ path: RemotePath, entries: [RemoteDirectoryEntry], history newHistory: NavigationHistory,
                            keepsBanner: Bool, selecting selectionAfterLoad: BrowserRow.ID?) {
        let previous = currentPath
        if path != previous, !keepsBanner, case .error = banner?.kind { banner = nil }
        currentPath = path
        history = newHistory
        loadedRows = DirectoryListing.rows(from: entries)
        totalCount = loadedRows.count
        isLoading = false
        loadingPath = nil
        if path != previous {
            // 回到上層時選取剛才所在的子資料夾（同 Finder）
            selection = Self.childOnTheWay(from: path, to: previous).map { [.path($0)] } ?? []
        }
        if let selectionAfterLoad { selection = [selectionAfterLoad] }
        rearrange()
    }

    /// `ancestor` 是 `descendant` 的上層時，回傳路徑上緊接在 `ancestor` 之下的那一層
    static func childOnTheWay(from ancestor: RemotePath, to descendant: RemotePath?) -> RemotePath? {
        guard let descendant, descendant.components.count > ancestor.components.count,
              Array(descendant.components.prefix(ancestor.components.count)) == ancestor.components else { return nil }
        return ancestor.appending(descendant.components[ancestor.components.count])
    }

    private func rearrange() {
        rows = DirectoryListing.arrange(loadedRows, sort: sortOrder, showHidden: showHidden)
        // 移除已不存在（或被隱藏）的選取
        let selected = selection
        if !selected.isEmpty {
            let visibleSelection = Set(rows.lazy.map(\.id).filter { selected.contains($0) })
            if visibleSelection != selected { selection = visibleSelection }
        }
        contentVersion += 1
    }
}
