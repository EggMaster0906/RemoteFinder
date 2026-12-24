import RemoteKitCore
import RemoteKitSSH
import RemoteKitSession
import RemoteKitTransfer
import SwiftUI

/// 一台主機的瀏覽畫面：工具列、提示橫幅、檔案清單、路徑列
struct FileBrowserView: View {
    let browser: BrowserModel
    let previews: PreviewController
    let transfers: TransferEngine
    @Bindable var window: WindowState
    /// 這次確認要求已自動顯示過；使用者取消後切換標籤頁不再重複跳出
    @State private var didPromptTrust = false

    private struct TrustPrompt: Equatable {
        let state: SessionState
        let isFront: Bool
    }

    var body: some View {
        content
            .navigationTitle(title)
            .navigationSubtitle(browser.alias)
            .toolbar { toolbar }
            .focusedSceneValue(\.browser, browser)
            .sheet(isPresented: $window.isTrustSheetPresented) {
                if case let .awaitingTrust(challenge) = browser.sessionState {
                    HostKeyTrustSheet(challenge: challenge, hostname: hostnameForSheet(challenge)) { trusted in
                        window.isTrustSheetPresented = false
                        if trusted { Task { await browser.trust(challenge) } }
                    }
                }
            }
            .sheet(isPresented: $window.isGoToFolderPresented) {
                GoToFolderSheet(browser: browser) { window.isGoToFolderPresented = false }
            }
            .sheet(isPresented: $window.isDrivePromptPresented) {
                DrivePromptSheet(browser: browser) { window.isDrivePromptPresented = false }
            }
            // 同一台主機可能開在多個標籤頁：只在最前面的標籤頁顯示指紋確認
            .onChange(of: TrustPrompt(state: browser.sessionState, isFront: window.isFront), initial: true) { _, prompt in
                guard case .awaitingTrust = prompt.state else {
                    didPromptTrust = false
                    if window.isTrustSheetPresented { window.isTrustSheetPresented = false }
                    return
                }
                if prompt.isFront, !didPromptTrust {
                    didPromptTrust = true
                    window.isTrustSheetPresented = true
                }
            }
    }

    private var title: String {
        guard let path = browser.currentPath else { return browser.alias }
        return path.lastComponent?.display ?? (path.platform == .windows ? "磁碟" : "/")
    }

    private func hostnameForSheet(_ challenge: HostKeyChallenge) -> String { challenge.hostPattern }

    // MARK: 內容

    @ViewBuilder
    private var content: some View {
        if browser.currentPath != nil, browser.sessionState.isConnected || isReconnecting {
            VStack(spacing: 0) {
                if let banner = browser.banner {
                    BannerView(banner: banner, onRetry: retryAction(for: banner), onDismiss: browser.dismissBanner)
                    Divider()
                }
                FileListTableView(browser: browser, previews: previews, transfers: transfers, windowState: window,
                                  isFront: window.isFront)
                    .overlay { emptyState }
                Divider()
                PathBar(browser: browser)
            }
        } else {
            ConnectionStatusView(browser: browser, window: window)
        }
    }

    private var isReconnecting: Bool {
        if case .reconnecting = browser.sessionState { true } else { false }
    }

    @ViewBuilder
    private var emptyState: some View {
        if browser.rows.isEmpty, !browser.isLoading {
            if browser.totalCount > 0 {
                ContentUnavailableView {
                    Label("沒有顯示的項目", systemImage: "eye.slash")
                } description: {
                    Text("這個資料夾只有隱藏項目。")
                } actions: {
                    Button("顯示隱藏檔") { browser.showHidden = true }
                }
            } else {
                ContentUnavailableView("資料夾是空的", systemImage: "folder")
                    .allowsHitTesting(false)
            }
        }
    }

    private func retryAction(for banner: BrowserBanner) -> (() -> Void)? {
        guard case .error = banner.kind, browser.sessionState.isConnected else { return nil }
        return { browser.refresh() }
    }

    // MARK: 工具列（HIG：toolbars.md › Item groupings；每項在選單列都有對應指令）

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ControlGroup {
                Button("上一頁", systemImage: "chevron.left") { browser.goBack() }
                    .disabled(!browser.canGoBack)
                    .help("上一頁（⌘[）")
                Button("下一頁", systemImage: "chevron.right") { browser.goForward() }
                    .disabled(!browser.canGoForward)
                    .help("下一頁（⌘]）")
            } label: {
                Label("上一頁／下一頁", systemImage: "chevron.left")
            }
            .controlGroupStyle(.navigation)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if browser.platform == .windows {
                DriveMenu(browser: browser, window: window)
            }
            Toggle(isOn: Binding(get: { browser.showHidden }, set: { browser.showHidden = $0 })) {
                Label("顯示隱藏檔", systemImage: browser.showHidden ? "eye" : "eye.slash")
            }
            .help(browser.showHidden ? "隱藏隱藏檔（⇧⌘.）" : "顯示隱藏檔（⇧⌘.）")
            .disabled(browser.currentPath == nil)

            if browser.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .help("正在讀取資料夾")
            } else {
                Button("重新整理", systemImage: "arrow.clockwise") { browser.refresh() }
                    .help("重新整理（⌘R）")
                    .disabled(!browser.sessionState.isConnected || browser.currentPath == nil)
            }
        }
    }
}

/// Windows 磁碟選單（F5）
struct DriveMenu: View {
    let browser: BrowserModel
    let window: WindowState

    var body: some View {
        Menu {
            ForEach(browser.drives, id: \.self) { drive in
                Toggle(isOn: Binding(get: { browser.currentDrive == drive },
                                     set: { _ in try? browser.switchDrive(drive.display) })) {
                    Text(drive.display)
                }
            }
            if !browser.drives.isEmpty { Divider() }
            Button("其他磁碟…") { window.isDrivePromptPresented = true }
        } label: {
            Label(browser.currentDrive?.display ?? "磁碟", systemImage: "internaldrive")
                .labelStyle(.titleAndIcon)
        }
        .help("切換磁碟")
        .disabled(!browser.sessionState.isConnected)
    }
}
