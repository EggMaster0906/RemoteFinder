import AppKit
import RemoteKitCore
import RemoteKitSession
import RemoteKitTransfer

enum UploadDrop {
    static func enqueue(_ files: [URL], into directory: RemotePath, browser: BrowserModel, hosts: HostListModel,
                        transfers: TransferEngine, coordinator: TabCoordinator) {
        let alias = browser.alias
        let session = browser.session
        // 不綁定發起上傳的標籤頁：它可能在上傳完成前就關閉
        let onChange: @Sendable () async -> Void = {
            await hosts.refreshBrowsers(showing: directory, on: alias)
        }
        let prompt: @Sendable (UploadConflict) async throws -> UploadConflict.Resolution = {
            try await confirm($0, alias: alias, window: coordinator.frontWindow())
        }
        Task { [weak browser] in
            for file in files {
                do {
                    try await transfers.upload(file, to: directory, alias: alias, session: session,
                                               resolveConflict: prompt, remoteDidChange: onChange)
                } catch {
                    browser?.showError(error)
                }
            }
        }
    }

    private static func confirm(_ conflict: UploadConflict, alias: String, window: NSWindow) async throws -> UploadConflict.Resolution {
        try Task.checkCancellation()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "「\(conflict.existing.name?.display ?? conflict.existing.path.displayString)」已存在"
        // 詢問可能出現在別的標籤頁上，因此註明位置
        let location = conflict.existing.path.parent.map { "位置：\(alias):\($0.displayString)\n" } ?? ""
        alert.informativeText = location + (conflict.existing.kind == .directory
            ? "取代會永久移除原有資料夾及其中的所有內容。"
            : "取代會永久移除原有項目。")
        let skip = alert.addButton(withTitle: "略過")
        skip.keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "保留兩者").keyEquivalent = "\r"
        let replace = alert.addButton(withTitle: "取代")
        replace.keyEquivalent = ""
        replace.hasDestructiveAction = true
        let response = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } onCancel: {
            Task { @MainActor in
                if window.sheets.contains(alert.window) {
                    window.endSheet(alert.window, returnCode: .abort)
                }
            }
        }
        try Task.checkCancellation()
        switch response {
        case .alertFirstButtonReturn: return .skip
        case .alertSecondButtonReturn: return .keepBoth
        case .alertThirdButtonReturn: return .replace
        default: throw CancellationError()
        }
    }
}
