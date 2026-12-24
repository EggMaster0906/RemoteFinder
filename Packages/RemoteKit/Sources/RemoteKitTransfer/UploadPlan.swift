import Foundation
import RemoteKitCore
import RemoteKitSession
import RemoteKitSSH
import Synchronization

public struct UploadConflict: Sendable {
    public enum Resolution: Sendable { case replace, skip, keepBoth }
    public let existing: RemoteItem
    public let incomingIsDirectory: Bool
}

struct UploadPlan: Sendable {
    struct File: Sendable {
        let local: URL
        let names: [RemoteName]
    }

    let isDirectory: Bool
    let directories: [[RemoteName]]
    let files: [File]
    let totalBytes: UInt64

    static func scan(_ local: URL, platform: HostPlatform) throws -> Self {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        var directories: [[RemoteName]] = []
        var files: [File] = []
        var totalBytes: UInt64 = 0
        var pending: [(URL, [RemoteName])] = [(local, [])]
        var isDirectory = false
        while let (url, names) = pending.popLast() {
            try Task.checkCancellation()
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { throw UploadError.unsupportedLocalItem(url.path) }
                if values.isDirectory == true {
                    if names.isEmpty { isDirectory = true }
                    directories.append(names)
                    let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: Array(keys))
                    var seen: [String: RemoteName] = [:]
                    for child in children {
                        let name = try RemoteFileOperations.name(child.lastPathComponent, on: platform)
                        if platform == .windows {
                            let key = child.lastPathComponent.lowercased()
                            if let previous = seen.updateValue(name, forKey: key), previous != name {
                                throw UploadError.localNameCollision(child.path)
                            }
                        }
                        pending.append((child, names + [name]))
                    }
                } else if values.isRegularFile == true {
                    files.append(File(local: url, names: names))
                    totalBytes += UInt64(max(0, values.fileSize ?? 0))
                } else {
                    throw UploadError.unsupportedLocalItem(url.path)
                }
            } catch let error as CocoaError {
                throw TransportError.localFile(path: url.path, message: error.localizedDescription)
            }
        }
        return Self(isDirectory: isDirectory, directories: directories, files: files, totalBytes: totalBytes)
    }

    func write(to root: RemotePath, using transport: any SFTPTransport, counter: ProgressCounter,
               concurrency: Int) async throws {
        for names in directories {
            try Task.checkCancellation()
            try await transport.makeDirectory(root.appending(names))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending = files[...]
            func schedule() {
                guard let file = pending.popFirst() else { return }
                let path = root.appending(file.names)
                group.addTask {
                    try Task.checkCancellation()
                    let values = try file.local.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw UploadError.unsupportedLocalItem(file.local.path)
                    }
                    let last = Mutex<UInt64>(0)
                    try await transport.upload(file.local, to: path) { value in
                        let delta = last.withLock { previous in
                            defer { previous = value }
                            return value &- previous
                        }
                        counter.addBytes(delta)
                    }
                    counter.addFiles(1)
                }
            }
            for _ in 0..<max(1, concurrency) { schedule() }
            while try await group.next() != nil {
                try Task.checkCancellation()
                schedule()
            }
        }
    }
}

enum UploadError: LocalizedError {
    case unsupportedLocalItem(String)
    case localNameCollision(String)

    var errorDescription: String? {
        switch self {
        case let .unsupportedLocalItem(path): "無法上傳「\(path)」：只支援一般檔案與資料夾"
        case let .localNameCollision(path): "目的地主機會將這些檔名視為相同：\(path)"
        }
    }
}
