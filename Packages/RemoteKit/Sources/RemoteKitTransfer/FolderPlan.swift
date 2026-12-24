import Foundation
import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession

/// 資料夾遞迴下載的清單：先列出全部內容，才能顯示總量與剩餘項目（F9、F10）
struct FolderPlan: Sendable {
    struct File: Sendable, Equatable {
        let remote: RemotePath
        /// 相對於下載根資料夾的本機名稱
        let relative: [String]
        let size: UInt64

        func localURL(under root: URL) -> URL {
            relative.reduce(root) { $0.appending(path: $1, directoryHint: .notDirectory) }
        }
    }

    struct Directory: Sendable, Equatable {
        let relative: [String]

        func localURL(under root: URL) -> URL {
            relative.reduce(root) { $0.appending(path: $1, directoryHint: .isDirectory) }
        }
    }

    var files: [File] = []
    var directories: [Directory] = []
    /// 略過的項目與原因（顯示用）
    var skipped: [String] = []

    var totalBytes: UInt64 { files.reduce(0) { $0 + $1.size } }

    /// 以廣度優先列出 `root` 底下的所有項目
    ///
    /// 略過而不中斷的情況：非 UTF-8 檔名（ADR-14）、指向資料夾的 symlink（避免循環）、
    /// 失效的 symlink、裝置檔等特殊項目、沒有權限讀取的子資料夾，以及本機檔案系統
    /// （不分大小寫、不分 Unicode 正規化）會視為同名的項目。連線錯誤則讓整項傳輸失敗。
    static func scan(_ root: RemotePath, session: HostSession) async throws -> FolderPlan {
        var plan = FolderPlan()
        var queue: [(path: RemotePath, relative: [String])] = [(root, [])]
        var index = 0
        while index < queue.count {
            try Task.checkCancellation()
            let (directory, relative) = queue[index]
            index += 1
            let entries: [RemoteDirectoryEntry]
            do {
                entries = try await session.withTransport { try await $0.listDirectory(directory) }
            } catch let error as TransportError where !relative.isEmpty && Self.isSkippable(error) {
                plan.skipped.append(Self.describe(relative, reason: "無法讀取"))
                continue
            }
            var localNames = Set<String>()
            for entry in Self.sorted(entries) {
                switch entry {
                case let .nameUnavailable(displayName):
                    plan.skipped.append(Self.describe(relative + [displayName], reason: "檔名不是 UTF-8"))
                case let .item(item):
                    guard let name = item.name?.utf8String else {
                        plan.skipped.append(Self.describe(relative + [item.name?.display ?? "?"], reason: "檔名不是 UTF-8"))
                        continue
                    }
                    let childRelative = relative + [name]
                    guard localNames.insert(Self.localKey(name)).inserted else {
                        plan.skipped.append(Self.describe(childRelative, reason: "與同資料夾的其他項目在 Mac 上同名"))
                        continue
                    }
                    try await plan.add(item, relative: childRelative, session: session, queue: &queue)
                }
            }
        }
        return plan
    }

    private mutating func add(_ item: RemoteItem, relative: [String], session: HostSession,
                              queue: inout [(path: RemotePath, relative: [String])]) async throws {
        switch item.kind {
        case .directory:
            directories.append(Directory(relative: relative))
            queue.append((item.path, relative))
        case .file:
            files.append(File(remote: item.path, relative: relative, size: item.size ?? 0))
        case .symlink:
            let target: RemoteItem
            do {
                target = try await session.withTransport { try await $0.stat(item.path) }
            } catch let error as TransportError {
                switch error {
                // SFTP 伺服器可能用找不到檔案回覆失效或循環的連結。
                case .noSuchFile, .permissionDenied, .operationFailed:
                    skipped.append(Self.describe(relative, reason: "無法讀取連結目標"))
                default:
                    throw error
                }
                return
            }
            switch target.kind {
            case .file: files.append(File(remote: item.path, relative: relative, size: target.size ?? 0))
            case .directory: skipped.append(Self.describe(relative, reason: "指向資料夾的連結"))
            default: skipped.append(Self.describe(relative, reason: "不是檔案或資料夾"))
            }
        case .other:
            skipped.append(Self.describe(relative, reason: "不是檔案或資料夾"))
        }
    }

    /// 路徑不存在、沒有權限：略過該項目繼續；其他錯誤（斷線等）讓整項失敗
    static func isSkippable(_ error: TransportError) -> Bool {
        switch error {
        case .noSuchFile, .permissionDenied: true
        default: false
        }
    }

    /// 本機檔案系統（APFS 預設）視為相同的名稱
    static func localKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func describe(_ relative: [String], reason: String) -> String {
        "\(relative.joined(separator: "/"))（\(reason)）"
    }

    /// 依原始 bytes 排序，讓同名衝突時保留的項目固定
    static func sorted(_ entries: [RemoteDirectoryEntry]) -> [RemoteDirectoryEntry] {
        entries.sorted { a, b in
            switch (a, b) {
            case let (.item(x), .item(y)):
                (x.name?.raw ?? Data()).lexicographicallyPrecedes(y.name?.raw ?? Data())
            case (.item, .nameUnavailable): true
            case (.nameUnavailable, .item): false
            case let (.nameUnavailable(x), .nameUnavailable(y)): x < y
            }
        }
    }
}
