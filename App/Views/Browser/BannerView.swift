import RemoteKitSession
import SwiftUI

/// 非阻斷的錯誤／狀態提示（F11）：顯示在清單上方，不打斷目前操作（HIG：feedback.md、alerts.md）
struct BannerView: View {
    let banner: BrowserBanner
    var onRetry: (() -> Void)?
    var onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            switch banner.kind {
            case .error:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            case .reconnecting:
                ProgressView().controlSize(.small)
            }
            Text(banner.message)
                .lineLimit(2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onRetry {
                Button("重試", action: onRetry)
                    .controlSize(.small)
            }
            if case .error = banner.kind {
                Button("關閉", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("關閉提示")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(banner.message)
    }
}
