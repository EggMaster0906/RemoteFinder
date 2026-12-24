import RemoteKitCore
import RemoteKitSession
import SwiftUI

/// ⌘⇧G 前往資料夾（F4）
struct GoToFolderSheet: View {
    let browser: BrowserModel
    let onClose: () -> Void
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        PromptSheet(title: "前往資料夾",
                    placeholder: browser.platform == .windows ? "C:\\Users\\admin" : "/home/user",
                    hint: "輸入完整路徑，或輸入 ~ 前往家目錄。",
                    actionTitle: "前往",
                    text: $text, error: error,
                    onSubmit: submit, onCancel: onClose)
            .onAppear { text = browser.currentPath?.displayString ?? "" }
    }

    private func submit() {
        do {
            try browser.go(toUserInput: text)
            onClose()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Windows 切換到其他磁碟（F5）
struct DrivePromptSheet: View {
    let browser: BrowserModel
    let onClose: () -> Void
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        PromptSheet(title: "切換磁碟",
                    placeholder: "D",
                    hint: "輸入磁碟代號，例如 D 或 E:。主機不一定會列出所有磁碟。",
                    actionTitle: "切換",
                    text: $text, error: error,
                    onSubmit: submit, onCancel: onClose)
    }

    private func submit() {
        do {
            try browser.switchDrive(text)
            onClose()
        } catch {
            self.error = "磁碟代號必須是一個英文字母，例如 D。"
        }
    }
}

/// 單一文字欄位的對話框：錯誤訊息顯示在欄位下方，不另開警告
struct PromptSheet: View {
    let title: String
    let placeholder: String
    let hint: String
    let actionTitle: String
    @Binding var text: String
    let error: String?
    let onSubmit: () -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            TextField(title, text: $text, prompt: Text(placeholder))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .labelsHidden()
                .focused($focused)
                .onSubmit(onSubmit)
            if let error {
                Label(error, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .font(.callout)
            } else {
                Text(hint).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = true }
    }
}
