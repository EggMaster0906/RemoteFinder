import AppKit
import RemoteKitCore
import RemoteKitSession
import RemoteKitSSH

enum RemotePathActions {
    static func copyTarget(_ rows: [BrowserRow], current: RemotePath?) -> RemotePath? {
        if rows.isEmpty { return current }
        guard rows.count == 1 else { return nil }
        return rows.first?.item?.path
    }

    static func terminalTarget(_ rows: [BrowserRow], current: RemotePath?) -> RemotePath? {
        if rows.count == 1, let item = rows.first?.item, item.kind == .directory { return item.path }
        return current
    }

    static func canCopy(_ rows: [BrowserRow], current: RemotePath?) -> Bool {
        copyTarget(rows, current: current)?.clipboardString() != nil
    }

    static func copy(_ path: RemotePath?, alias: String? = nil) {
        guard let text = path?.clipboardString(hostAlias: alias) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func openTerminal(at path: RemotePath?, browser: BrowserModel) {
        guard let path, browser.sessionState.isConnected else { return }
        Task {
            do {
                var knownHosts: [URL] = []
                let appTrustStore = HostKeyVerifier.standard().appTrustStore
                if FileManager.default.fileExists(atPath: appTrustStore.path),
                   let profile = await browser.session.profile {
                    knownHosts = profile.knownHostsFiles + [appTrustStore]
                }
                let command = try TerminalSessionCommand(alias: browser.alias, path: path, knownHostsFiles: knownHosts)
                try await launch(command)
            } catch {
                browser.showError(error)
            }
        }
    }

    private static func launch(_ command: TerminalSessionCommand) async throws {
        let workspace = NSWorkspace.shared
        guard let terminal = workspace.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty")
            ?? workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw TerminalSessionError.terminalUnavailable
        }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: "RemoteFinder-Terminal-\(UUID().uuidString)", directoryHint: .isDirectory)
        let file = directory.appending(path: "RemoteFinder.command")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            guard fm.createFile(atPath: file.path, contents: Data(command.script.utf8),
                                attributes: [.posixPermissions: 0o700]) else {
                throw TerminalSessionError.couldNotCreateLauncher
            }
            _ = try await workspace.open([file], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}
