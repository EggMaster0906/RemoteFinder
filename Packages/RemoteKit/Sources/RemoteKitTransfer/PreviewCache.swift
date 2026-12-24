import CryptoKit
import Foundation
import RemoteKitCore

/// 快取項目的身分：哪台主機的哪個遠端路徑
public struct PreviewCacheKey: Hashable, Sendable {
    public let alias: String
    public let path: RemotePath

    public init(alias: String, path: RemotePath) {
        self.alias = alias
        self.path = path
    }

    /// `sha256(alias + NUL + SFTP 路徑 bytes)` 的十六進位字串（§3.4）。以 bytes 計算，非 UTF-8 檔名也不會碰撞。
    public var digest: String {
        var data = Data(alias.utf8)
        data.append(0)
        data.append(path.sftpBytes)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 遠端檔案的版本：`mtime + size` 任一不同即視為已變更（§3.4）
public struct RemoteFileVersion: Hashable, Sendable, Codable {
    public let size: UInt64
    public let modified: Date

    public init(size: UInt64, modified: Date) {
        self.size = size
        self.modified = modified
    }

    /// 伺服器未提供大小或修改時間時無法判斷，回傳 nil（一律重新下載）
    public init?(_ item: RemoteItem) {
        guard let size = item.size, let modified = item.modified else { return nil }
        self.init(size: size, modified: modified)
    }
}

public enum PreviewCacheError: Error, Equatable, Sendable, LocalizedError {
    case fileSystem(path: String, message: String)

    public var errorDescription: String? {
        switch self {
        case let .fileSystem(path, message): "預覽快取錯誤：\(path)（\(message)）"
        }
    }
}

/// Quick Look 與「以預設 App 開啟」用的本機唯讀副本（§3.4 PreviewCache、ADR-6、ADR-7、ADR-8）
///
/// - 位置：`<root>/<digest>/<原始檔名>`，保留原始副檔名讓 Quick Look（含 QLMarkdown）判斷類型
/// - metadata：`<root>/<digest>.json`，記錄遠端版本、檔名、大小與最後使用時間
/// - 檔案權限 `0444`，表達「修改不會回存」
/// - 總量超過上限時依最後使用時間（LRU）淘汰
public actor PreviewCache {
    public static let defaultCapacity: UInt64 = 2 * 1024 * 1024 * 1024
    /// `$TMPDIR/RemoteFinder/cache/`：每位使用者獨立，不使用 `/tmp`（ADR-7）
    public static var defaultRoot: URL {
        FileManager.default.temporaryDirectory.appending(path: "RemoteFinder/cache", directoryHint: .isDirectory)
    }

    struct Metadata: Codable, Equatable {
        var fileName: String
        var version: RemoteFileVersion
        var bytes: UInt64
        var lastAccess: Date
    }

    public nonisolated let root: URL
    public nonisolated let capacity: UInt64
    private let now: @Sendable () -> Date
    private var index: [String: Metadata] = [:]
    private var loaded = false
    private let fileManager = FileManager()

    static let log = RemoteKitLog.logger("PreviewCache")

    public init(root: URL = PreviewCache.defaultRoot, capacity: UInt64 = PreviewCache.defaultCapacity,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.capacity = capacity
        self.now = now
    }

    // MARK: 路徑規則

    /// 本機副本的位置（不論是否存在）
    public nonisolated func fileURL(for key: PreviewCacheKey, fileName: String) -> URL {
        entryDirectory(key.digest).appending(path: fileName, directoryHint: .notDirectory)
    }

    nonisolated func entryDirectory(_ digest: String) -> URL {
        root.appending(path: digest, directoryHint: .isDirectory)
    }

    nonisolated func metadataURL(_ digest: String) -> URL {
        root.appending(path: "\(digest).json", directoryHint: .notDirectory)
    }

    nonisolated var partialRoot: URL { root.appending(path: ".partial", directoryHint: .isDirectory) }

    /// 以已發布的 metadata 快速取得本機副本，供 Quick Look 在背景驗證遠端版本前顯示。
    nonisolated func publishedFile(for key: PreviewCacheKey) -> URL? {
        let digest = key.digest
        guard let data = try? Data(contentsOf: metadataURL(digest)),
              let metadata = try? JSONDecoder().decode(Metadata.self, from: data) else { return nil }
        let url = entryDirectory(digest).appending(path: metadata.fileName, directoryHint: .notDirectory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 本機檔名：遠端檔名的 UTF-8 字串（非 UTF-8 名稱在清單中已停用，這裡以顯示名稱備援）
    public nonisolated static func localFileName(for path: RemotePath) -> String {
        guard let name = path.lastComponent else { return "untitled" }
        return name.utf8String ?? name.display
    }

    // MARK: 查詢

    /// 版本相符的本機副本；同時更新最後使用時間
    public func cachedFile(for key: PreviewCacheKey, version: RemoteFileVersion) -> URL? {
        loadIfNeeded()
        let digest = key.digest
        guard var meta = index[digest], meta.version == version else { return nil }
        let url = entryDirectory(digest).appending(path: meta.fileName, directoryHint: .notDirectory)
        guard fileManager.fileExists(atPath: url.path) else {
            remove(digest)
            return nil
        }
        meta.lastAccess = now()
        index[digest] = meta
        writeMetadata(meta, digest)
        return url
    }

    /// 不論版本的本機副本（離線時的備援）
    public func anyCachedFile(for key: PreviewCacheKey) -> URL? {
        loadIfNeeded()
        let digest = key.digest
        guard let meta = index[digest] else { return nil }
        let url = entryDirectory(digest).appending(path: meta.fileName, directoryHint: .notDirectory)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// 快取中所有副本的總大小
    public var totalBytes: UInt64 {
        loadIfNeeded()
        return index.values.reduce(0) { $0 + $1.bytes }
    }

    public var entryCount: Int {
        loadIfNeeded()
        return index.count
    }

    // MARK: 寫入

    /// 由 `write` 把遠端內容寫到暫存位置，完成後移入快取、設為唯讀並淘汰超量項目。
    /// `write` 失敗或取消時不留下任何檔案，原本的副本（若有）也保持不變。
    public func store(_ key: PreviewCacheKey, version: RemoteFileVersion, fileName: String,
                      write: @Sendable (URL) async throws -> Void) async throws -> URL {
        loadIfNeeded()
        let staging = partialRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let partial = staging.appending(path: fileName, directoryHint: .notDirectory)
        try createDirectory(staging)
        defer { try? fileManager.removeItem(at: staging) }

        try await write(partial)
        try Task.checkCancellation()

        // write 期間可能有其他呼叫寫入同一 key：以這次的結果為準
        let digest = key.digest
        let directory = entryDirectory(digest)
        let destination = directory.appending(path: fileName, directoryHint: .notDirectory)
        remove(digest)
        do {
            try createDirectory(directory)
            try fileManager.moveItem(at: partial, to: destination)
            try fileManager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: destination.path)
        } catch {
            try? fileManager.removeItem(at: directory)
            throw PreviewCacheError.fileSystem(path: destination.path, message: error.localizedDescription)
        }
        let bytes = (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.uint64Value ?? 0
        let meta = Metadata(fileName: fileName, version: version, bytes: bytes, lastAccess: now())
        index[digest] = meta
        writeMetadata(meta, digest)
        evict(keeping: digest)
        return destination
    }

    /// 清除所有副本（「清除預覽快取」）
    public func clear() {
        loadIfNeeded()
        index.removeAll()
        guard let contents = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for url in contents where url.lastPathComponent != ".partial" {
            try? fileManager.removeItem(at: url)
        }
        Self.log.info("已清除預覽快取")
    }

    // MARK: 內部

    /// 第一次使用時讀入磁碟上的 metadata；缺少檔案的項目與殘留的暫存檔一併清掉
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        try? fileManager.removeItem(at: partialRoot)
        guard let contents = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        let decoder = JSONDecoder()
        for url in contents where url.pathExtension == "json" {
            let digest = url.deletingPathExtension().lastPathComponent
            guard let data = try? Data(contentsOf: url), let meta = try? decoder.decode(Metadata.self, from: data),
                  fileManager.fileExists(atPath: entryDirectory(digest).appending(path: meta.fileName).path) else {
                remove(digest)
                continue
            }
            index[digest] = meta
        }
        // 沒有 metadata 的資料夾是中斷的寫入
        for url in contents where isDirectory(url) && url.lastPathComponent != ".partial" && index[url.lastPathComponent] == nil {
            try? fileManager.removeItem(at: url)
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private func evict(keeping kept: String) {
        var total = index.values.reduce(0) { $0 + $1.bytes }
        guard total > capacity else { return }
        for (digest, meta) in index.sorted(by: { $0.value.lastAccess < $1.value.lastAccess }) where digest != kept {
            remove(digest)
            total -= meta.bytes
            Self.log.debug("LRU 淘汰 \(meta.fileName, privacy: .private)（\(meta.bytes) bytes）")
            if total <= capacity { break }
        }
    }

    private func remove(_ digest: String) {
        index[digest] = nil
        try? fileManager.removeItem(at: entryDirectory(digest))
        try? fileManager.removeItem(at: metadataURL(digest))
    }

    private func writeMetadata(_ meta: Metadata, _ digest: String) {
        do {
            try JSONEncoder().encode(meta).write(to: metadataURL(digest), options: .atomic)
        } catch {
            Self.log.error("無法寫入快取 metadata：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func createDirectory(_ url: URL) throws {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw PreviewCacheError.fileSystem(path: url.path, message: error.localizedDescription)
        }
    }
}
