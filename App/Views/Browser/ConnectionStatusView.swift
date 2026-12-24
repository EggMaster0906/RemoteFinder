import RemoteKitSession
import SwiftUI

/// 尚未顯示資料夾時的連線狀態（F2、F11）
struct ConnectionStatusView: View {
    let browser: BrowserModel
    let window: WindowState

    var body: some View {
        switch browser.sessionState {
        case .disconnected:
            ContentUnavailableView {
                Label("未連線", systemImage: "bolt.horizontal.circle")
            } description: {
                Text("「\(browser.alias)」目前沒有連線。")
            } actions: {
                Button("連線") { browser.connect() }
                    .buttonStyle(.borderedProminent)
            }
        case .connecting, .reconnecting, .connected:
            // connected 但尚未列出家目錄時也顯示載入中
            ProgressView("正在連線到「\(browser.alias)」…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .awaitingTrust:
            ContentUnavailableView {
                Label("需要確認主機身分", systemImage: "questionmark.circle")
            } description: {
                Text("第一次連線到「\(browser.alias)」，請先比對主機金鑰指紋。")
            } actions: {
                Button("檢視指紋…") { window.isTrustSheetPresented = true }
                    .buttonStyle(.borderedProminent)
                Button("中斷連線") { browser.disconnect() }
            }
        case let .failed(failure):
            failureView(failure)
        }
    }

    @ViewBuilder
    private func failureView(_ failure: SessionFailure) -> some View {
        switch failure.kind {
        case .hostKeyRejected:
            // 金鑰不符或已撤銷：不提供「仍要連線」（§3.4）
            ContentUnavailableView {
                Label("已拒絕連線", systemImage: "xmark.shield.fill")
                    .foregroundStyle(.red)
            } description: {
                Text(failure.message)
                Text("如果你確定主機金鑰確實已更換，請先更新 known_hosts 中的紀錄再重新連線。")
            }
        default:
            ContentUnavailableView {
                Label(title(for: failure.kind), systemImage: symbol(for: failure.kind))
            } description: {
                Text(failure.message)
                    .textSelection(.enabled)
            } actions: {
                Button("重新連線") { browser.connect() }
            }
        }
    }

    private func title(for kind: SessionFailure.Kind) -> String {
        switch kind {
        case .authentication: "登入失敗"
        case .configuration: "SSH 設定有誤"
        case .network, .hostKeyRejected: "無法連線"
        }
    }

    private func symbol(for kind: SessionFailure.Kind) -> String {
        switch kind {
        case .authentication: "key.slash"
        case .configuration: "doc.badge.gearshape"
        case .network, .hostKeyRejected: "wifi.exclamationmark"
        }
    }
}
