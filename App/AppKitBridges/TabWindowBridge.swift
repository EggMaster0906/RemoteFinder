import AppKit
import SwiftUI

/// 取得 SwiftUI 內容所在的 `NSWindow`，並在視窗顯示前交給 `TabCoordinator`
struct TabWindowAttachment: NSViewRepresentable {
    let state: WindowState
    let request: UUID?
    /// 游標停留在標籤頁上時顯示的說明
    let toolTip: String?

    func makeNSView(context: Context) -> AttachmentView {
        let view = AttachmentView()
        view.onWindow = { [state, request] window in state.coordinator.attach(state, to: window, request: request) }
        return view
    }

    func updateNSView(_ view: AttachmentView, context: Context) {
        view.toolTipText = toolTip
    }

    final class AttachmentView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        var toolTipText: String? { didSet { window?.tab.toolTip = toolTipText } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            onWindow?(window)
            onWindow = nil
            window.tab.toolTip = toolTipText
        }
    }
}

/// 插在視窗與其 window controller 之間的 responder：接手標籤列的「＋」與紅色關閉按鈕。
/// SwiftUI 的 window controller 沒有提供自訂這兩個動作的方法。
final class TabWindowResponder: NSResponder {
    private weak var window: NSWindow?
    private weak var state: WindowState?
    private weak var coordinator: TabCoordinator?

    init(window: NSWindow, state: WindowState, coordinator: TabCoordinator) {
        self.window = window
        self.state = state
        self.coordinator = coordinator
        super.init()
        nextResponder = window.nextResponder
        window.nextResponder = self
        if let button = window.standardWindowButton(.closeButton) {
            button.target = self
            button.action = #selector(closeWholeWindow(_:))
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didBecomeMain), name: NSWindow.didBecomeMainNotification, object: window)
        center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func newWindowForTab(_ sender: Any?) {
        guard let state else { return }
        coordinator?.openTab(state.tab.destination(), from: state)
    }

    /// 紅色按鈕關閉整個視窗；按住 ⌥ 時關閉所有視窗（macOS 慣例）
    @objc private func closeWholeWindow(_ sender: Any?) {
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            coordinator?.closeAllWindows()
        } else {
            coordinator?.closeWindow(window)
        }
    }

    @objc private func didBecomeMain() {
        if let state { coordinator?.bringToFront(state) }
    }

    @objc private func willClose() {
        // nextResponder 不會保留物件，釋放前先還原
        window?.nextResponder = nextResponder
        if let state { coordinator?.detach(state) }
    }
}
