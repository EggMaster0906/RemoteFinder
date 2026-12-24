import AppKit
import RemoteKitCore
import RemoteKitSession
import RemoteKitTransfer
import UniformTypeIdentifiers

/// 拖出的遠端項目（F9）。拖曳開始時記下主機的 session，放開後才開始下載。
struct DraggedRemoteItem: Sendable {
    let alias: String
    let item: RemoteItem
    let session: HostSession
}

/// 從檔案清單拖到 Finder：以 file promise 在放開的位置下載（ADR-15、F9）。
///
/// 資料夾另外附上 App 內部型別，讓同一次拖曳也能放到側邊欄的主機上（F19）。
nonisolated final class RemoteFilePromiseProvider: NSFilePromiseProvider {
    /// 資料夾的顯示路徑（App 內部拖曳用；實際路徑由 `SidebarDrag` 傳遞）
    var internalFolderPath: String?

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if internalFolderPath != nil { types.append(.remoteFinderFolder) }
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .remoteFinderFolder { return internalFolderPath }
        return super.pasteboardPropertyList(forType: type)
    }
}

extension NSPasteboard.PasteboardType {
    nonisolated static let remoteFinderFolder = NSPasteboard.PasteboardType(UTType.remoteFinderFolder.identifier)
}

/// file promise 的 delegate：Finder 要求寫入時把下載交給 `TransferEngine`，
/// 等這次下載結束（完成、失敗或取消）才回報 Finder。
final class DragOutProvider: NSObject, NSFilePromiseProviderDelegate {
    let transfers: TransferEngine
    /// AppKit 要求以 OperationQueue 呼叫 delegate；這裡只啟動 Task，不在 queue 上等待。
    /// `nonisolated`：`operationQueue(for:)` 會在背景執行緒讀取它。
    nonisolated private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.eggmaster.RemoteFinder.file-promise"
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(transfers: TransferEngine) {
        self.transfers = transfers
    }

    /// 清單中的一列可以拖出時，回傳它的 pasteboard writer
    func provider(for dragged: DraggedRemoteItem) -> RemoteFilePromiseProvider? {
        let type: UTType
        switch dragged.item.kind {
        case .directory:
            type = .folder
        case .file, .symlink:
            let ext = dragged.item.name.map { ($0.display as NSString).pathExtension } ?? ""
            type = UTType(filenameExtension: ext) ?? .data
        case .other:
            return nil
        }
        let provider = RemoteFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = dragged
        if dragged.item.kind == .directory { provider.internalFolderPath = dragged.item.path.displayString }
        return provider
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        guard let dragged = provider.userInfo as? DraggedRemoteItem else { return "untitled" }
        return PreviewCache.localFileName(for: dragged.item.path)
    }

    /// SDK 將此方法標為 `@MainActor`，但接收端使用 `NSFilePromiseReceiver` 時，
    /// 系統會從 file coordination 的背景 queue 呼叫，因此不可假設在主執行緒。
    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        guard let dragged = provider.userInfo as? DraggedRemoteItem else {
            completionHandler(CocoaError(.fileNoSuchFile))
            return
        }
        let transfers = transfers
        Task {
            let id = await transfers.download(dragged.item, alias: dragged.alias, session: dragged.session, to: url)
            let record = await transfers.waitUntilFinished(id)
            switch record?.state {
            case .completed:
                completionHandler(nil)
            case let .failed(message):
                completionHandler(CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: message]))
            default:
                completionHandler(CocoaError(.userCancelled))
            }
        }
    }
}

/// 右鍵「下載」與「檔案 › 下載」：存到使用者的「下載項目」資料夾（同名時改名，不覆寫）
enum Downloader {
    static func download(_ items: [RemoteItem], from browser: BrowserModel, transfers: TransferEngine) {
        guard let folder = folder else { return }
        let alias = browser.alias, session = browser.session
        Task {
            for item in items {
                let destination = folder.appending(path: PreviewCache.localFileName(for: item.path),
                                                   directoryHint: item.kind == .directory ? .isDirectory : .notDirectory)
                await transfers.download(item, alias: alias, session: session, to: destination)
            }
        }
    }

    /// 使用者的「下載項目」；開發測試時可用 `-DownloadsFolder <路徑>` 啟動參數改到暫存位置
    static var folder: URL? {
        if let override = UserDefaults.standard.string(forKey: "DownloadsFolder"), !override.isEmpty {
            return URL(filePath: override, directoryHint: .isDirectory)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    /// 可以下載的選取項目（全部都是檔案、資料夾或 symlink 才可下載）
    static func downloadable(_ rows: [BrowserRow]) -> [RemoteItem] {
        let items = rows.filter(\.isEnabled).compactMap(\.item).filter { $0.kind != .other }
        return items.count == rows.count ? items : []
    }
}
