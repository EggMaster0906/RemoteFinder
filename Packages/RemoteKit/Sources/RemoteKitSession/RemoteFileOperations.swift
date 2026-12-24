import Foundation
import RemoteKitCore
import RemoteKitSSH

public enum RemoteFileOperationError: LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case invalidLocation(String)
    case alreadyExists(String)
    case changed(String)
    case unreadableName(String)
    case operationInProgress
    case recoveryNeeded(path: String, message: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidName(name): "無法使用這個檔名：「\(name)」"
        case let .invalidLocation(path): "無法在這個位置執行檔案操作：\(path)"
        case let .alreadyExists(path): "已有同名項目：\(path)"
        case let .changed(path): "遠端項目已變更，請重新整理後再試：\(path)"
        case .operationInProgress: "有檔案操作正在進行，請稍後再試"
        case let .unreadableName(path): "資料夾包含無法操作的檔名：\(path)"
        case let .recoveryNeeded(path, message): "請檢查遠端暫存位置「\(path)」（\(message)）"
        }
    }
}

public enum RemoteFileOperations {
    public static func validateDirectory(_ directory: RemotePath) throws {
        guard !directory.isCurrentDirectory, !(directory.platform == .windows && directory.isRoot) else {
            throw RemoteFileOperationError.invalidLocation(directory.displayString)
        }
    }

    public static func name(_ input: String, on platform: HostPlatform) throws -> RemoteName {
        guard let name = RemoteName(input), !input.unicodeScalars.contains("\u{FFFD}") else {
            throw RemoteFileOperationError.invalidName(input)
        }
        if platform == .windows {
            let forbidden = CharacterSet(charactersIn: "<>:\"\\|?*").union(.controlCharacters)
            let stem = input.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            let device = stem.trimmingCharacters(in: .whitespaces).uppercased()
            let numberedDevices = ["COM", "LPT"].contains(String(device.prefix(3))) &&
                device.count == 4 && "123456789¹²³".contains(device.suffix(1))
            guard input.rangeOfCharacter(from: forbidden) == nil, !input.hasSuffix("."), !input.hasSuffix(" "),
                  !["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(device), !numberedDevices else {
                throw RemoteFileOperationError.invalidName(input)
            }
        }
        return name
    }

    public static func namesMatch(_ a: RemoteName, _ b: RemoteName, on platform: HostPlatform) -> Bool {
        if a == b { return true }
        guard platform == .windows, let first = a.utf8String, let second = b.utf8String else { return false }
        return first.compare(second, options: [.caseInsensitive, .literal], locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    /// READDIR 保留連結本身的類型，也能找到指向不存在目標的連結。
    public static func entry(at path: RemotePath, using transport: any SFTPTransport) async throws -> RemoteItem? {
        guard let parent = path.parent, let name = path.lastComponent else {
            throw RemoteFileOperationError.invalidLocation(path.displayString)
        }
        let entries = try await transport.listDirectory(parent)
        let items = entries.compactMap { entry -> RemoteItem? in
            guard case let .item(item) = entry, let candidate = item.name, item.path.parent == parent,
                  namesMatch(candidate, name, on: path.platform) else { return nil }
            return item
        }
        return items.first { $0.path == path } ?? items.first
    }

    /// 資料夾可能是從側邊欄或經過符號連結開啟的。解析一次後，以同一個位置進行操作。
    static func location(_ directory: RemotePath, using transport: any SFTPTransport) async throws -> RemotePath {
        try validateDirectory(directory)
        let canonical = try await transport.realpath(directory)
        try validateDirectory(canonical)
        return canonical
    }

    static func currentItem(_ item: RemoteItem, under directory: RemotePath,
                            using transport: any SFTPTransport) async throws -> RemoteItem {
        guard let name = item.name, let input = name.utf8String else {
            throw RemoteFileOperationError.invalidLocation(item.path.displayString)
        }
        let validName = try Self.name(input, on: directory.platform)
        let path = directory.appending(validName)
        guard let current = try await entry(at: path, using: transport), current.path == path,
              current.kind == item.kind, current.size == item.size, current.modified == item.modified else {
            throw RemoteFileOperationError.changed(item.path.displayString)
        }
        return current
    }

    static func rename(_ item: RemoteItem, to newName: RemoteName, using transport: any SFTPTransport) async throws {
        guard let parent = item.path.parent, let oldName = item.name else {
            throw RemoteFileOperationError.invalidLocation(item.path.displayString)
        }
        let target = parent.appending(newName)
        guard target != item.path else { return }
        let existing = try await entry(at: target, using: transport)
        let caseOnly = parent.platform == .windows && namesMatch(oldName, newName, on: parent.platform)
        guard existing == nil || (caseOnly && existing?.path == item.path) else {
            throw RemoteFileOperationError.alreadyExists(target.displayString)
        }
        if !caseOnly {
            try await transport.rename(item.path, to: target)
            return
        }

        let staging = try await makeStagingDirectory(in: parent, using: transport)
        let temporary = staging.appending(try name("original", on: parent.platform))
        do {
            try await transport.rename(item.path, to: temporary)
        } catch {
            try? await transport.removeDirectory(staging)
            throw error
        }
        do {
            try await transport.rename(temporary, to: target)
        } catch let renameError {
            do {
                try await transport.rename(temporary, to: item.path)
            } catch {
                throw RemoteFileOperationError.recoveryNeeded(path: temporary.displayString, message: error.localizedDescription)
            }
            try? await transport.removeDirectory(staging)
            throw renameError
        }
        do {
            try await transport.removeDirectory(staging)
        } catch {
            throw RemoteFileOperationError.recoveryNeeded(path: staging.displayString, message: error.localizedDescription)
        }
    }

    /// 先完整列出，避免遇到無法存取的子目錄或無法編碼的名稱時已刪除部分內容。
    public static func deletionPlan(for item: RemoteItem, using transport: any SFTPTransport) async throws -> [RemoteItem] {
        guard let parent = item.path.parent, let filename = item.name?.utf8String else {
            throw RemoteFileOperationError.invalidLocation(item.path.displayString)
        }
        try validateDirectory(parent)
        _ = try name(filename, on: item.path.platform)
        let canonicalParent = try await transport.realpath(parent)
        var pending = [item]
        var plan: [RemoteItem] = []
        while let next = pending.popLast() {
            try Task.checkCancellation()
            plan.append(next)
            guard next.kind == .directory else { continue }
            let expected = canonicalParent.appending(Array(next.path.components.dropFirst(parent.components.count)))
            let resolved = try await transport.realpath(next.path)
            guard sameLocation(resolved, expected) else { throw RemoteFileOperationError.changed(next.path.displayString) }
            let entries = try await transport.listDirectory(next.path)
            for entry in entries {
                guard case let .item(child) = entry, child.path.parent == next.path, let filename = child.name?.utf8String else {
                    throw RemoteFileOperationError.unreadableName(next.path.displayString)
                }
                _ = try name(filename, on: child.path.platform)
                pending.append(child)
            }
        }
        return Array(plan.reversed())
    }

    /// 只在使用者確認，或清理本次操作自己建立的暫存項目後呼叫。
    public static func remove(_ plan: [RemoteItem], using transport: any SFTPTransport) async throws {
        var previousParent: RemotePath?
        for item in plan {
            try Task.checkCancellation()
            // 在進入另一個父目錄時再次檢查，避免順著列出後才換成的符號連結刪除。
            guard let parent = item.path.parent else { throw RemoteFileOperationError.invalidLocation(item.path.displayString) }
            if parent != previousParent {
                let resolved = try await transport.realpath(parent)
                guard sameLocation(resolved, parent) else { throw RemoteFileOperationError.changed(parent.displayString) }
                previousParent = parent
            }
            if item.kind == .directory {
                try await transport.removeDirectory(item.path)
            } else {
                try await transport.removeFile(item.path)
            }
        }
    }

    private static func sameLocation(_ a: RemotePath, _ b: RemotePath) -> Bool {
        a.platform == b.platform && a.components.count == b.components.count &&
            zip(a.components, b.components).allSatisfy { namesMatch($0, $1, on: a.platform) }
    }

    public static func makeStagingDirectory(in parent: RemotePath, using transport: any SFTPTransport) async throws -> RemotePath {
        let directory = parent.appending(try name(".remotefinder-\(UUID().uuidString).tmp", on: parent.platform))
        try await transport.makeDirectory(directory)
        return directory
    }
}
