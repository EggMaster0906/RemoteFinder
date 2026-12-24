import AppKit
import Observation
import RemoteKitSession
import SwiftUI

/// 管理所有標籤頁（F20、ADR-17）。每個標籤頁是一個原生視窗，由 AppKit 合併成標籤列。
@MainActor
@Observable
final class TabCoordinator {
    /// 以 `openWindow` 開新視窗時附帶的要求；視窗建立後依編號取回
    private struct Request {
        var destination: BrowserTab.Destination?
        /// 要併入哪個視窗的標籤列；nil 表示獨立視窗
        weak var source: NSWindow?
    }

    static let windowID = "main"

    /// 開啟中的標籤頁，最近使用的在最前面
    private var states: [WindowState] = []
    @ObservationIgnored private var requests: [UUID: Request] = [:]
    /// 由 SwiftUI 的環境提供；沒有視窗時選單指令也需要它
    @ObservationIgnored var openWindow: OpenWindowAction?

    /// 最前面的標籤頁。傳輸面板、指紋確認與預取只跟隨它
    var front: WindowState? { states.first }

    /// 最前面標籤頁的視窗；沒有視窗時等到下次開啟
    func frontWindow() async throws -> NSWindow {
        for await window in Observations({ self.front?.window }) {
            guard let window else { continue }
            // 新視窗在登記後才顯示
            while !window.isVisible, !window.isMiniaturized { try await Task.sleep(for: .milliseconds(50)) }
            return window
        }
        throw CancellationError()
    }

    // MARK: 開啟

    /// 在 `source` 右邊開新標籤頁並切過去；沒有來源視窗時開新視窗
    func openTab(_ destination: BrowserTab.Destination?, from source: WindowState?) {
        open(Request(destination: destination, source: source?.window))
    }

    func openWindow(_ destination: BrowserTab.Destination?) {
        open(Request(destination: destination, source: nil))
    }

    private func open(_ request: Request) {
        let id = UUID()
        requests[id] = request
        openWindow?(id: Self.windowID, value: id)
    }

    /// 標籤頁的內容首次出現時，前往要求的位置
    func start(_ state: WindowState, request id: UUID?) {
        guard let id, let destination = requests[id]?.destination else { return }
        requests[id]?.destination = nil
        state.tab.open(destination)
    }

    // MARK: 視窗

    /// 視窗建立後、顯示前呼叫：併入來源視窗的標籤列
    func attach(_ state: WindowState, to window: NSWindow, request id: UUID?) {
        guard state.window == nil else { return }
        window.tabbingIdentifier = "RemoteFinder.browser"
        state.window = window
        state.responder = TabWindowResponder(window: window, state: state, coordinator: self)
        states.append(state)
        if let id, let source = requests[id]?.source, source.isVisible {
            source.addTabbedWindow(window, ordered: .above)
            window.makeKeyAndOrderFront(nil)
        }
        if id != nil { bringToFront(state) }
    }

    func bringToFront(_ state: WindowState) {
        guard front !== state, let index = states.firstIndex(where: { $0 === state }) else { return }
        states.insert(states.remove(at: index), at: 0)
    }

    /// 視窗關閉：釋放瀏覽狀態。連線與傳輸由所有標籤頁共用，不受影響
    func detach(_ state: WindowState) {
        states.removeAll { $0 === state }
        state.responder = nil
        state.returnToHostChooser()
    }

    // MARK: 關閉

    /// ⌘W：還有其他標籤頁時關閉目前標籤頁；最後一個標籤頁回到「選擇主機」；已在該畫面時關閉視窗
    func closeTab(_ window: NSWindow?) {
        guard let window else { return }
        guard let state = state(for: window) else {
            // Quick Look 面板、「關於」視窗等
            window.performClose(nil)
            return
        }
        if Self.tabs(of: window).count > 1 || state.tab.selectedAlias == nil {
            Self.close(window)
        } else {
            state.returnToHostChooser()
        }
    }

    /// 關閉整個視窗，包括其中所有標籤頁
    func closeWindow(_ window: NSWindow?) {
        guard let window else { return }
        guard state(for: window) != nil else {
            window.performClose(nil)
            return
        }
        for tab in Self.tabs(of: window) { Self.close(tab) }
    }

    func closeAllWindows() {
        for window in states.compactMap(\.window) { Self.close(window) }
    }

    private func state(for window: NSWindow) -> WindowState? { states.first { $0.window === window } }

    private static func tabs(of window: NSWindow) -> [NSWindow] { window.tabbedWindows ?? [window] }

    /// 顯示對話框的標籤頁不關閉
    private static func close(_ window: NSWindow) {
        guard window.attachedSheet == nil else {
            NSSound.beep()
            return
        }
        window.close()
    }
}
