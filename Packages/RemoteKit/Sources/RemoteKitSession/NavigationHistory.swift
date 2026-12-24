import RemoteKitCore

/// 上一頁／下一頁（F4 ⌘[ ⌘]）
public struct NavigationHistory: Sendable, Equatable {
    public private(set) var current: RemotePath?
    public private(set) var backStack: [RemotePath] = []
    public private(set) var forwardStack: [RemotePath] = []

    public init() {}

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }

    /// 前往新位置：目前位置推入上一頁，清空下一頁。前往同一位置不改變歷史。
    public mutating func visit(_ path: RemotePath) {
        guard path != current else { return }
        if let current { backStack.append(current) }
        forwardStack.removeAll()
        current = path
    }

    public mutating func goBack() -> RemotePath? {
        guard let target = backStack.popLast() else { return nil }
        if let current { forwardStack.append(current) }
        current = target
        return target
    }

    public mutating func goForward() -> RemotePath? {
        guard let target = forwardStack.popLast() else { return nil }
        if let current { backStack.append(current) }
        current = target
        return target
    }

    /// 回到上一個狀態（導航失敗時復原）
    public mutating func restore(_ snapshot: NavigationHistory) { self = snapshot }
}
