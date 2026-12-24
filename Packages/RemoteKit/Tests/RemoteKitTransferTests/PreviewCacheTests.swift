import Foundation
import RemoteKitCore
import Synchronization
import Testing
@testable import RemoteKitTransfer

@Suite("PreviewCache")
struct PreviewCacheTests {
    let root = FileManager.default.temporaryDirectory
        .appending(path: "PreviewCacheTests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func key(_ path: String, alias: String = "host") -> PreviewCacheKey {
        PreviewCacheKey(alias: alias, path: try! RemotePath(sftpString: path, platform: .posix))
    }

    let v1 = RemoteFileVersion(size: 5, modified: Date(timeIntervalSince1970: 1_700_000_000))
    let v2 = RemoteFileVersion(size: 5, modified: Date(timeIntervalSince1970: 1_700_000_100))

    func writer(_ text: String) -> @Sendable (URL) async throws -> Void {
        { url in try Data(text.utf8).write(to: url) }
    }

    @Test func pathKeepsOriginalFileNameAndExtension() async throws {
        let cache = PreviewCache(root: root)
        let k = key("/home/u/notes/README.md")
        let url = try await cache.store(k, version: v1, fileName: "README.md", write: writer("hello"))
        #expect(url.lastPathComponent == "README.md")
        #expect(url.pathExtension == "md")
        #expect(url.deletingLastPathComponent().lastPathComponent == k.digest)
        #expect(url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL)
        #expect(url == cache.fileURL(for: k, fileName: "README.md"))
    }

    @Test func digestIsSHA256OfAliasAndPathBytes() {
        let k = key("/a/b.txt")
        #expect(k.digest.count == 64)
        #expect(k.digest != key("/a/b.txt", alias: "other").digest)
        #expect(k.digest != key("/a/c.txt").digest)
        // alias 與路徑之間以 NUL 分隔，不會因串接而碰撞
        let a = PreviewCacheKey(alias: "a/", path: try! RemotePath(sftpString: "/c", platform: .posix))
        let b = PreviewCacheKey(alias: "a", path: try! RemotePath(sftpString: "//c", platform: .posix))
        #expect(a.digest != b.digest)
    }

    @Test func storedFileIsReadOnly() async throws {
        let cache = PreviewCache(root: root)
        let url = try await cache.store(key("/x.txt"), version: v1, fileName: "x.txt", write: writer("hello"))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.int16Value == 0o444)
        #expect(!FileManager.default.isWritableFile(atPath: url.path))
    }

    @Test func hitOnlyWhenVersionMatches() async throws {
        let cache = PreviewCache(root: root)
        let k = key("/x.txt")
        #expect(await cache.cachedFile(for: k, version: v1) == nil)
        let url = try await cache.store(k, version: v1, fileName: "x.txt", write: writer("hello"))
        #expect(await cache.cachedFile(for: k, version: v1) == url)
        #expect(await cache.cachedFile(for: k, version: v2) == nil)
        #expect(await cache.cachedFile(for: k, version: RemoteFileVersion(size: 6, modified: v1.modified)) == nil)
        // 版本不符時仍可作為離線備援
        #expect(await cache.anyCachedFile(for: k) == url)
    }

    @Test func storingNewVersionReplacesContent() async throws {
        let cache = PreviewCache(root: root)
        let k = key("/x.txt")
        _ = try await cache.store(k, version: v1, fileName: "x.txt", write: writer("old"))
        let url = try await cache.store(k, version: v2, fileName: "x.txt", write: writer("new!!"))
        #expect(try String(contentsOf: url, encoding: .utf8) == "new!!")
        #expect(await cache.cachedFile(for: k, version: v2) == url)
        #expect(await cache.cachedFile(for: k, version: v1) == nil)
        #expect(await cache.entryCount == 1)
    }

    @Test func metadataSurvivesNewInstance() async throws {
        let first = PreviewCache(root: root)
        let k = key("/x.txt")
        let url = try await first.store(k, version: v1, fileName: "x.txt", write: writer("hello"))
        let second = PreviewCache(root: root)
        #expect(await second.cachedFile(for: k, version: v1) == url)
        #expect(await second.totalBytes == 5)
    }

    @Test func failedWriteLeavesNothingAndKeepsPreviousCopy() async throws {
        struct Boom: Error {}
        let cache = PreviewCache(root: root)
        let k = key("/x.txt")
        let url = try await cache.store(k, version: v1, fileName: "x.txt", write: writer("hello"))
        await #expect(throws: Boom.self) {
            try await cache.store(k, version: v2, fileName: "x.txt") { partial in
                try Data("half".utf8).write(to: partial)
                throw Boom()
            }
        }
        #expect(await cache.cachedFile(for: k, version: v1) == url)
        let partials = (try? FileManager.default.contentsOfDirectory(atPath: cache.partialRoot.path)) ?? []
        #expect(partials.isEmpty)
    }

    @Test func evictsLeastRecentlyUsedOverCapacity() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 0))
        let tick: @Sendable () -> Date = { clock.withLock { $0 = $0.addingTimeInterval(1); return $0 } }
        let cache = PreviewCache(root: root, capacity: 12, now: tick)
        let a = key("/a.txt"), b = key("/b.txt"), c = key("/c.txt"), d = key("/d.txt")
        _ = try await cache.store(a, version: v1, fileName: "a.txt", write: writer("aaaa"))
        _ = try await cache.store(b, version: v1, fileName: "b.txt", write: writer("bbbb"))
        _ = try await cache.store(c, version: v1, fileName: "c.txt", write: writer("cccc"))
        // 使用 a，讓 b 成為最久未使用
        #expect(await cache.cachedFile(for: a, version: v1) != nil)
        _ = try await cache.store(d, version: v1, fileName: "d.txt", write: writer("dddd"))
        #expect(await cache.cachedFile(for: b, version: v1) == nil)
        #expect(await cache.cachedFile(for: a, version: v1) != nil)
        #expect(await cache.cachedFile(for: c, version: v1) != nil)
        #expect(await cache.cachedFile(for: d, version: v1) != nil)
        #expect(await cache.totalBytes <= 12)
    }

    @Test func keepsSingleFileLargerThanCapacity() async throws {
        let cache = PreviewCache(root: root, capacity: 2)
        let k = key("/big.bin")
        let url = try await cache.store(k, version: v1, fileName: "big.bin", write: writer("0123456789"))
        #expect(await cache.cachedFile(for: k, version: v1) == url)
    }

    @Test func clearRemovesEverything() async throws {
        let cache = PreviewCache(root: root)
        let k = key("/x.txt")
        let url = try await cache.store(k, version: v1, fileName: "x.txt", write: writer("hello"))
        await cache.clear()
        #expect(await cache.cachedFile(for: k, version: v1) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await cache.totalBytes == 0)
    }

    @Test func localFileNameUsesRemoteName() throws {
        let path = try RemotePath(sftpString: "/C:/Users/admin/報告 v2.pdf", platform: .windows)
        #expect(PreviewCache.localFileName(for: path) == "報告 v2.pdf")
    }
}
