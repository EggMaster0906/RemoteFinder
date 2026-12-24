import Foundation
import RemoteKitCore
import RemoteKitSSH
import Synchronization

/// 側邊欄中主機底下的資料夾（F19、ADR-16）
public struct SidebarFolder: Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case home, desktop, documents, downloads
        /// 使用者加入的資料夾
        case custom
    }

    public let kind: Kind
    public let path: RemotePath

    public init(kind: Kind, path: RemotePath) {
        self.kind = kind
        self.path = path
    }

    public var id: RemotePath { path }

    /// 側邊欄顯示的名稱：常用資料夾一律以中文名稱顯示，實際路徑放在說明文字
    public var title: String {
        switch kind {
        case .home: path.lastComponent?.display ?? "家目錄"
        case .desktop: "桌面"
        case .documents: "文件"
        case .downloads: "下載"
        case .custom: path.lastComponent?.display ?? path.displayString
        }
    }

    /// 家目錄固定顯示，其他都可以移除
    public var isRemovable: Bool { kind != .home }
}

// MARK: 偵測

/// 偵測家目錄底下的桌面、文件、下載。只使用讀取類操作（`read`、`stat`）。
public enum StandardFolderDetector {
    static let standardKinds: [SidebarFolder.Kind] = [.desktop, .documents, .downloads]

    /// 回傳家目錄與實際存在的常用資料夾（依固定順序）
    public static func detect(home: RemotePath, transport: any SFTPTransport) async -> [SidebarFolder] {
        var xdg: [String: String] = [:]
        if home.platform != .windows {
            let file = home.appending([RemoteName(".config")!, RemoteName("user-dirs.dirs")!])
            if let data = try? await transport.read(file, offset: 0, length: 16 * 1024),
               let text = String(data: data, encoding: .utf8) {
                xdg = parseUserDirs(text)
            }
        }
        var found = [SidebarFolder(kind: .home, path: home)]
        for (kind, paths) in candidates(home: home, xdg: xdg) {
            for path in paths {
                if let item = try? await transport.stat(path), item.kind == .directory {
                    found.append(SidebarFolder(kind: kind, path: path))
                    break
                }
            }
        }
        return found
    }

    /// 每種常用資料夾依序嘗試的位置
    static func candidates(home: RemotePath, xdg: [String: String]) -> [(SidebarFolder.Kind, [RemotePath])] {
        standardKinds.map { kind in
            let english = englishName(kind)
            switch home.platform {
            case .windows:
                // 一般位置優先；不存在時改用 OneDrive 重新導向後的位置
                return (kind, [append(home, [english]), append(home, ["OneDrive", english])].compactMap { $0 })
            case .posix, .unknown:
                var paths: [RemotePath] = []
                if let value = xdg[xdgKey(kind)], let resolved = resolveXDG(value, home: home), resolved != home {
                    paths.append(resolved)
                }
                if let fallback = append(home, [english]), !paths.contains(fallback) { paths.append(fallback) }
                return (kind, paths)
            }
        }
    }

    static func englishName(_ kind: SidebarFolder.Kind) -> String {
        switch kind {
        case .desktop: "Desktop"
        case .documents: "Documents"
        case .downloads: "Downloads"
        case .home, .custom: ""
        }
    }

    static func xdgKey(_ kind: SidebarFolder.Kind) -> String {
        switch kind {
        case .desktop: "XDG_DESKTOP_DIR"
        case .documents: "XDG_DOCUMENTS_DIR"
        case .downloads: "XDG_DOWNLOAD_DIR"
        case .home, .custom: ""
        }
    }

    /// 解析 `~/.config/user-dirs.dirs`：`XDG_DESKTOP_DIR="$HOME/桌面"`
    static func parseUserDirs(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    /// `$HOME/桌面` → 家目錄下的路徑；絕對路徑直接使用；其他格式不採用
    static func resolveXDG(_ value: String, home: RemotePath) -> RemotePath? {
        if value == "$HOME" || value == "$HOME/" { return home }
        if value.hasPrefix("$HOME/") {
            return append(home, value.dropFirst("$HOME/".count).split(separator: "/").map(String.init))
        }
        if value.hasPrefix("/") {
            return try? RemotePath(sftpString: value, platform: home.platform)
        }
        return nil
    }

    static func append(_ base: RemotePath, _ components: [String]) -> RemotePath? {
        var names: [RemoteName] = []
        for component in components where !component.isEmpty {
            guard let name = RemoteName(component) else { return nil }
            names.append(name)
        }
        return base.appending(names)
    }
}

// MARK: 持久化

/// 一台主機的側邊欄資料
public struct SidebarHostRecord: Codable, Equatable, Sendable {
    /// 上次連線時偵測到的家目錄與常用資料夾
    public var detected: [StoredFolder] = []
    /// 使用者加入的資料夾（依加入順序）
    public var custom: [StoredPath] = []
    /// 使用者移除的自動偵測項目（不再顯示）
    public var removed: [StoredPath] = []
    public var isExpanded = false

    public init() {}
}

/// 以 SFTP bytes 保存的路徑（非 UTF-8 檔名也能無損還原）
public struct StoredPath: Codable, Hashable, Sendable {
    public let platform: HostPlatform
    public let bytes: Data

    public init(_ path: RemotePath) {
        platform = path.platform
        bytes = path.sftpBytes
    }

    public var path: RemotePath? { try? RemotePath(sftpBytes: bytes, platform: platform) }
}

public struct StoredFolder: Codable, Hashable, Sendable {
    public let kind: SidebarFolder.Kind
    public let path: StoredPath

    public init(_ folder: SidebarFolder) {
        kind = folder.kind
        path = StoredPath(folder.path)
    }

    public var folder: SidebarFolder? { path.path.map { SidebarFolder(kind: kind, path: $0) } }
}

public protocol SidebarStore: Sendable {
    func load() -> [String: SidebarHostRecord]
    func save(_ records: [String: SidebarHostRecord])
}

public final class InMemorySidebarStore: SidebarStore {
    private let records = Mutex<[String: SidebarHostRecord]>([:])
    public init() {}
    public func load() -> [String: SidebarHostRecord] { records.withLock { $0 } }
    public func save(_ value: [String: SidebarHostRecord]) { records.withLock { $0 = value } }
}

/// JSON 檔（預設 `~/Library/Application Support/RemoteFinder/sidebar.json`）
public final class JSONSidebarStore: SidebarStore {
    public let url: URL
    private static let log = RemoteKitLog.logger("SidebarStore")

    public init(url: URL) { self.url = url }

    public static func standard() -> JSONSidebarStore {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return JSONSidebarStore(url: support.appending(path: "RemoteFinder/sidebar.json"))
    }

    public func load() -> [String: SidebarHostRecord] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: SidebarHostRecord].self, from: data)) ?? [:]
    }

    public func save(_ records: [String: SidebarHostRecord]) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(records).write(to: url, options: .atomic)
        } catch {
            Self.log.error("無法寫入側邊欄設定：\(error.localizedDescription, privacy: .public)")
        }
    }
}
