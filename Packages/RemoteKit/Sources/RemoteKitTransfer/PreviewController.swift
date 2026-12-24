import Foundation
import RemoteKitCore
import RemoteKitSession

/// App 共用的預覽入口：選取預取（F7）、Quick Look（F6）、以預設 App 開啟（F8）。
///
/// 不是 `@Observable`：會在表格更新期間被呼叫，不能改變 SwiftUI 觀察中的狀態。
@MainActor
public final class PreviewController {
    /// 選取預取的大小上限（§3.4）
    public nonisolated static let prefetchLimit: UInt64 = 10 * 1024 * 1024

    public let loader: PreviewLoader
    private var prefetch: (key: PreviewCacheKey, task: Task<Void, Never>)?

    static let log = RemoteKitLog.logger("Preview")

    public init(loader: PreviewLoader) {
        self.loader = loader
    }

    deinit { prefetch?.task.cancel() }

    /// `$TMPDIR/RemoteFinder/cache/`，上限 2 GB；與下載佇列共用 `scheduler` 的名額
    public static func standard(scheduler: TransferScheduler) -> PreviewController {
        PreviewController(loader: PreviewLoader(cache: PreviewCache(), scheduler: scheduler))
    }

    /// 可以預覽或開啟的列：檔案，或可能指向檔案的 symlink
    public static func isPreviewable(_ row: BrowserRow) -> Bool {
        guard let kind = row.item?.kind else { return false }
        return kind == .file || kind == .symlink
    }

    // MARK: 選取預取（F7）

    /// 選取改變時呼叫（可重複呼叫）。只選一個 ≤ 10 MB 的檔案時在背景預取，選取移開即取消。
    public func selectionChanged(_ rows: [BrowserRow], in browser: BrowserModel) {
        let target = Self.prefetchTarget(rows, connected: browser.sessionState.isConnected)
        let key = target.map { PreviewCacheKey(alias: browser.alias, path: $0) }
        guard key != prefetch?.key else { return }
        prefetch?.task.cancel()
        prefetch = nil
        guard let key, let path = target else { return }
        let loader = loader, session = browser.session, alias = browser.alias
        prefetch = (key, Task {
            do {
                _ = try await loader.localCopy(of: path, alias: alias, session: session, priority: .prefetch)
            } catch {
                // 預取失敗不打擾使用者；真的預覽時會再試並顯示錯誤
                if !(error is CancellationError) {
                    Self.log.debug("預取失敗：\(error.localizedDescription, privacy: .public)")
                }
            }
        })
    }

    static func prefetchTarget(_ rows: [BrowserRow], connected: Bool) -> RemotePath? {
        guard connected, rows.count == 1, let item = rows[0].item, item.kind == .file,
              let size = item.size, size <= prefetchLimit else { return nil }
        return item.path
    }

    /// 目前預取中的檔案（測試用）
    var prefetchingPath: RemotePath? { prefetch?.key.path }

    // MARK: 預覽與開啟（F6、F8）

    /// 最新的本機唯讀副本。取消呼叫端的 Task 即放棄等待（其他等待者不受影響）。
    public func localCopy(of row: BrowserRow, in browser: BrowserModel) async throws -> URL {
        guard let item = row.item else { throw PreviewError.notAFile(row.displayName) }
        return try await loader.localCopy(of: item.path, alias: browser.alias, session: browser.session)
    }

    /// 之前取得、仍在快取中的副本（可能已過期；呼叫端應再以 `localCopy` 驗證）
    public func knownCopy(of row: BrowserRow, in browser: BrowserModel) -> URL? {
        guard let path = row.item?.path else { return nil }
        return loader.cache.publishedFile(for: PreviewCacheKey(alias: browser.alias, path: path))
    }

    /// 「清除預覽快取」
    public func clearCache() async {
        prefetch?.task.cancel()
        prefetch = nil
        await loader.cache.clear()
    }
}
