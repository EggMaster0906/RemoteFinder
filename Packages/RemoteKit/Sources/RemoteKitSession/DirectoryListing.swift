import Foundation
import RemoteKitCore

/// 檔案清單的一列（F3）。`item` 為 nil 表示名稱無法無損取得（ADR-14），顯示但停用所有操作。
public struct BrowserRow: Identifiable, Hashable, Sendable {
    public enum ID: Hashable, Sendable {
        case path(RemotePath)
        /// 同一資料夾內可能有多筆無法解碼的名稱，以列表中的順序區分
        case unavailable(index: Int)
    }

    public let id: ID
    public let item: RemoteItem?
    public let displayName: String

    public var isEnabled: Bool { item != nil }
    /// 以 `.` 開頭的名稱（⌘⇧. 切換）
    public var isHidden: Bool { displayName.hasPrefix(".") }
    public var isDirectory: Bool { item?.kind == .directory }
    /// 小寫副檔名（沒有則為空字串），供「種類」排序
    public var fileExtension: String {
        guard item?.kind != .directory, let dot = displayName.lastIndex(of: "."),
              dot != displayName.startIndex else { return "" }
        return displayName[displayName.index(after: dot)...].lowercased()
    }

    public init(item: RemoteItem) {
        self.id = .path(item.path)
        self.item = item
        self.displayName = item.name?.display ?? item.path.displayString
    }

    public init(unavailableName: String, index: Int) {
        self.id = .unavailable(index: index)
        self.item = nil
        self.displayName = unavailableName
    }
}

public enum SortColumn: String, Sendable, CaseIterable {
    case name, size, modified, kind, permissions
}

public struct BrowserSortOrder: Sendable, Hashable {
    public var column: SortColumn
    public var ascending: Bool

    public init(_ column: SortColumn, ascending: Bool = true) {
        self.column = column
        self.ascending = ascending
    }

    public static let `default` = BrowserSortOrder(.name)
}

/// 目錄列表的排序與過濾（F3）。純函式，不依賴 UI。
public enum DirectoryListing {
    public static func rows(from entries: [RemoteDirectoryEntry]) -> [BrowserRow] {
        var unavailable = 0
        return entries.map { entry in
            switch entry {
            case let .item(item):
                return BrowserRow(item: item)
            case let .nameUnavailable(name):
                defer { unavailable += 1 }
                return BrowserRow(unavailableName: name, index: unavailable)
            }
        }
    }

    /// 資料夾一律在前（不受排序方向影響，同 Finder「資料夾保持在最上方」），其餘依欄位排序；
    /// 值相同時以名稱、再以原始 bytes 決定順序，確保結果穩定。
    public static func arrange(_ rows: [BrowserRow], sort: BrowserSortOrder, showHidden: Bool) -> [BrowserRow] {
        let visible = showHidden ? rows : rows.filter { !$0.isHidden }
        switch sort.column {
        case .name:
            return visible.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return namePrecedes(a, b, ascending: sort.ascending)
            }
        case .size:
            return sorted(visible, ascending: sort.ascending) { $0.item?.size }
        case .modified:
            return sorted(visible, ascending: sort.ascending) { $0.item?.modified }
        case .kind:
            return sorted(visible, ascending: sort.ascending) { $0.fileExtension }
        case .permissions:
            return sorted(visible, ascending: sort.ascending) { $0.item?.permissionString }
        }
    }

    private static func sorted<Value: Comparable>(_ rows: [BrowserRow], ascending: Bool,
                                                   by key: (BrowserRow) -> Value?) -> [BrowserRow] {
        // 權限字串和副檔名每列只需計算一次。
        rows.map { (row: $0, key: key($0)) }.sorted { a, b in
            if a.row.isDirectory != b.row.isDirectory { return a.row.isDirectory }
            if (a.key == nil) != (b.key == nil) { return b.key == nil }
            if let x = a.key, let y = b.key, x != y { return ascending ? x < y : x > y }
            return namePrecedes(a.row, b.row, ascending: ascending)
        }.map(\.row)
    }

    private static func namePrecedes(_ a: BrowserRow, _ b: BrowserRow, ascending: Bool) -> Bool {
        let order = a.displayName.localizedStandardCompare(b.displayName)
        if order == .orderedSame { return tieBreak(a, b) }
        return ascending ? order == .orderedAscending : order == .orderedDescending
    }

    /// NFC／NFD 等價的名稱在 localizedStandardCompare 下相同，最後以 raw bytes 區分
    static func tieBreak(_ a: BrowserRow, _ b: BrowserRow) -> Bool {
        switch (a.id, b.id) {
        case let (.path(x), .path(y)):
            let xr = x.lastComponent?.raw ?? Data(), yr = y.lastComponent?.raw ?? Data()
            return xr.lexicographicallyPrecedes(yr)
        case let (.unavailable(i), .unavailable(j)): return i < j
        case (.path, .unavailable): return true
        case (.unavailable, .path): return false
        }
    }
}
