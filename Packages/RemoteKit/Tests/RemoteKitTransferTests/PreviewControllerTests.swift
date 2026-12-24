import Foundation
import RemoteKitCore
import RemoteKitSession
import Testing
@testable import RemoteKitTransfer

@MainActor
@Suite("PreviewController")
struct PreviewControllerTests {
    func row(_ path: RemotePath, kind: RemoteItem.Kind = .file, size: UInt64?) -> BrowserRow {
        BrowserRow(item: RemoteItem(path: path, kind: kind, size: size, modified: Date(timeIntervalSince1970: 1_700_000_000),
                                    permissions: nil))
    }

    func connectedBrowser(_ h: PreviewHarness) async -> BrowserModel {
        let browser = BrowserModel(alias: "test-host", session: h.session)
        browser.start()
        _ = await waitUntil { await MainActor.run { browser.sessionState.isConnected } }
        return browser
    }

    @Test func prefetchTargetRules() {
        let p = try! RemotePath(sftpString: "/a.txt", platform: .posix)
        let small = row(p, size: 1024)
        #expect(PreviewController.prefetchTarget([small], connected: true) == p)
        #expect(PreviewController.prefetchTarget([small], connected: false) == nil)
        #expect(PreviewController.prefetchTarget([small, small], connected: true) == nil)
        #expect(PreviewController.prefetchTarget([row(p, size: PreviewController.prefetchLimit)], connected: true) == p)
        #expect(PreviewController.prefetchTarget([row(p, size: PreviewController.prefetchLimit + 1)], connected: true) == nil)
        #expect(PreviewController.prefetchTarget([row(p, kind: .directory, size: nil)], connected: true) == nil)
        #expect(PreviewController.prefetchTarget([BrowserRow(unavailableName: "?", index: 0)], connected: true) == nil)
    }

    @Test func prefetchesSelectedSmallFileThenPreviewIsCached() async throws {
        let h = await PreviewHarness()
        let p = h.path("/home/u/notes.md")
        await h.transport.put(p, "# notes")
        let browser = await connectedBrowser(h)
        let controller = PreviewController(loader: h.loader)
        let r = row(p, size: 7)
        controller.selectionChanged([r], in: browser)
        #expect(await waitUntil {
            await h.loader.cache.anyCachedFile(for: PreviewCacheKey(alias: "test-host", path: p)) != nil
        })
        // 之後的預覽直接使用快取，不再下載
        let url = try await controller.localCopy(of: r, in: browser)
        #expect(try String(contentsOf: url, encoding: .utf8) == "# notes")
        #expect(await h.transport.downloadCount == 1)
    }

    @Test func movingSelectionCancelsPrefetch() async throws {
        let h = await PreviewHarness()
        let a = h.path("/home/u/a.txt"), b = h.path("/home/u/b.txt")
        await h.transport.put(a, "aaaa")
        await h.transport.put(b, "bbbb")
        await h.transport.hold()
        let browser = await connectedBrowser(h)
        let controller = PreviewController(loader: h.loader)
        controller.selectionChanged([row(a, size: 4)], in: browser)
        #expect(await waitUntil { await h.transport.downloadCount == 1 })
        controller.selectionChanged([row(b, size: 4)], in: browser)
        #expect(controller.prefetchingPath == b)
        #expect(await waitUntil { await h.transport.cancelledDownloads == 1 })
        // 同一選取重複通知不會重新開始
        controller.selectionChanged([row(b, size: 4)], in: browser)
        #expect(await waitUntil { await h.transport.downloadCount == 2 })
        await h.transport.releaseDownloads()
        controller.selectionChanged([], in: browser)
        #expect(controller.prefetchingPath == nil)
    }

    @Test func largeFileIsNotPrefetched() async throws {
        let h = await PreviewHarness()
        let p = h.path("/home/u/big.iso")
        await h.transport.put(p, "x")
        let browser = await connectedBrowser(h)
        let controller = PreviewController(loader: h.loader)
        controller.selectionChanged([row(p, size: 50 * 1024 * 1024)], in: browser)
        #expect(controller.prefetchingPath == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await h.transport.downloadCount == 0)
    }

    @Test func clearCacheRemovesCopies() async throws {
        let h = await PreviewHarness()
        let p = h.path("/home/u/a.txt")
        await h.transport.put(p, "data")
        let browser = await connectedBrowser(h)
        let controller = PreviewController(loader: h.loader)
        let r = row(p, size: 4)
        #expect(controller.knownCopy(of: r, in: browser) == nil)
        let url = try await controller.localCopy(of: r, in: browser)
        #expect(controller.knownCopy(of: r, in: browser) == url)
        await controller.clearCache()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(controller.knownCopy(of: r, in: browser) == nil)
    }

    @Test func knownCopiesFollowPublishedCacheAcrossControllersAndEviction() async throws {
        let h = await PreviewHarness()
        let a = h.path("/home/u/a.txt"), b = h.path("/home/u/b.txt")
        await h.transport.put(a, "aaaa")
        await h.transport.put(b, "bbbb")
        let browser = await connectedBrowser(h)
        let cache = PreviewCache(root: h.cacheRoot.appending(path: "small-cache"), capacity: 4)
        let loader = PreviewLoader(cache: cache)
        let first = PreviewController(loader: loader)
        let second = PreviewController(loader: loader)
        let firstRow = row(a, size: 4), secondRow = row(b, size: 4)
        let oldCopy = try await first.localCopy(of: firstRow, in: browser)
        #expect(second.knownCopy(of: firstRow, in: browser) == oldCopy)
        let newCopy = try await second.localCopy(of: secondRow, in: browser)
        #expect(first.knownCopy(of: firstRow, in: browser) == nil)
        #expect(first.knownCopy(of: secondRow, in: browser) == newCopy)
        await second.clearCache()
    }
}
