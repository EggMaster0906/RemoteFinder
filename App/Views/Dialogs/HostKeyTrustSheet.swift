import AppKit
import RemoteKitSSH
import SwiftUI

/// 指紋確認（F2、§3.4）。沒有預設按鈕，讓使用者讀完再決定（HIG：alerts.md › Buttons）；Esc 取消。
struct HostKeyTrustSheet: View {
    let challenge: HostKeyChallenge
    let hostname: String
    let onDecision: (_ trusted: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text("無法確認「\(challenge.alias)」的身分")
                        .font(.headline)
                    Text("RemoteFinder 沒有這台主機（\(hostname)）的 \(challenge.key.keyType) 金鑰紀錄。請與主機上的指紋比對，確認相同後再信任。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !challenge.otherKnownTypes.isEmpty {
                Label {
                    Text("此主機已有其他類型的已知金鑰（\(challenge.otherKnownTypes.joined(separator: "、"))），但沒有 \(challenge.key.keyType) 的紀錄。若你沒有預期主機會改用這種金鑰，請先向主機管理者確認。")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.yellow.opacity(0.12), in: .rect(cornerRadius: 8))
                .accessibilityElement(children: .combine)
            }

            GroupBox {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("金鑰類型").foregroundStyle(.secondary)
                        Text(challenge.key.keyType).monospaced()
                    }
                    GridRow {
                        Text("SHA256 指紋").foregroundStyle(.secondary)
                        HStack(alignment: .firstTextBaseline) {
                            Text(challenge.key.fingerprintSHA256)
                                .monospaced()
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button("拷貝", systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(challenge.key.fingerprintSHA256, forType: .string)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("拷貝指紋")
                        }
                    }
                }
                .padding(4)
            }

            Text("在主機上執行 ssh-keygen -lf 搭配對應的 host key 公鑰檔即可查看指紋。信任後只會記錄在 RemoteFinder 自己的清單，不會修改 ~/.ssh/known_hosts。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("取消", role: .cancel) { onDecision(false) }
                    .keyboardShortcut(.cancelAction)
                Button("信任並連線") { onDecision(true) }
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
