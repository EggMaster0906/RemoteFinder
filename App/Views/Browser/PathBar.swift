import RemoteKitCore
import RemoteKitSession
import SwiftUI

/// 路徑列（麵包屑，F4）。依 HIG 放在視窗內容底部、而非工具列（path-controls.md › Best practices），
/// 與 Finder 的路徑列位置相同；最右側顯示項目數。
struct PathBar: View {
    let browser: BrowserModel

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        let crumbs = browser.breadcrumbs
                        ForEach(Array(crumbs.enumerated()), id: \.offset) { index, path in
                            if index > 0 {
                                Image(systemName: "chevron.compact.right")
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            crumb(path, isCurrent: index == crumbs.count - 1)
                                .id(index)
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .onChange(of: browser.currentPath, initial: true) {
                    proxy.scrollTo(browser.breadcrumbs.count - 1, anchor: .trailing)
                }
            }
            Text(countText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .padding(.trailing, 10)
        }
        .font(.callout)
        .frame(height: 28)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("路徑")
    }

    private func crumb(_ path: RemotePath, isCurrent: Bool) -> some View {
        Button {
            browser.open(path)
        } label: {
            Label(label(for: path), systemImage: symbol(for: path))
                .lineLimit(1)
        }
        .buttonStyle(.accessoryBar)
        .controlSize(.small)
        .fontWeight(isCurrent ? .semibold : .regular)
        .disabled(isCurrent || !browser.sessionState.isConnected)
        .help(path.displayString)
    }

    /// 根目錄以主機名稱表示（同 Finder 以磁碟名稱表示根目錄）
    private func label(for path: RemotePath) -> String {
        path.lastComponent?.display ?? browser.alias
    }

    private func symbol(for path: RemotePath) -> String {
        if path.isRoot { return browser.platform == .windows ? "pc" : "server.rack" }
        if path.platform == .windows, path.components.count == 1 { return "internaldrive" }
        if path == browser.homePath { return "house" }
        return "folder"
    }

    private var countText: String {
        let shown = browser.rows.count
        let hidden = browser.totalCount - shown
        return hidden > 0 ? "\(shown) 個項目（另有 \(hidden) 個隱藏）" : "\(shown) 個項目"
    }
}
