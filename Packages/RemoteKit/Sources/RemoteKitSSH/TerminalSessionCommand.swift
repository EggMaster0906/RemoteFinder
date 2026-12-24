import Foundation
import RemoteKitCore

public enum TerminalSessionError: LocalizedError, Equatable, Sendable {
    case terminalUnavailable
    case couldNotCreateLauncher

    public var errorDescription: String? {
        switch self {
        case .terminalUnavailable: "找不到 Ghostty 或 macOS「終端機」"
        case .couldNotCreateLauncher: "無法建立終端機啟動檔"
        }
    }
}

/// 由使用者在本機 Terminal 啟動互動式 OpenSSH。RemoteFinder 的 SFTP 工作階段不執行指令。
public struct TerminalSessionCommand: Sendable {
    let arguments: [String]
    let pathHint: String?

    public init(alias: String, path: RemotePath, knownHostsFiles: [URL]) throws {
        guard HostCatalog.isValidAlias(alias) else { throw HostCatalogError.invalidAlias(alias) }
        guard !path.isCurrentDirectory, let remote = path.sftpString, !containsReplacementCharacter(remote) else {
            throw TransportError.pathNotEncodable(path.displayString)
        }
        var options = [
            "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "CheckHostIP=no",
            "ControlMaster=no", "ControlPath=none", "PermitLocalCommand=no",
            "ClearAllForwardings=yes", "RemoteCommand=none",
        ]
        if !knownHostsFiles.isEmpty {
            // 這層引號由 OpenSSH 解析。整個 -o 引數另外以 shell 引號保護。
            options.append("UserKnownHostsFile=" + knownHostsFiles.map(Self.configFilename).joined(separator: " "))
        }
        let common = ["-t"] + options.flatMap { ["-o", $0] } + ["--", alias]
        if path.platform == .windows {
            arguments = common
            pathHint = "遠端資料夾：\(path.displayString)"
        } else {
            arguments = common + ["cd \(Self.quote(remote)) && exec \"$SHELL\" -l"]
            pathHint = nil
        }
    }

    public var script: String {
        var lines = ["#!/bin/sh", "/bin/rm -f \"$0\"", "/bin/rmdir \"$(/usr/bin/dirname \"$0\")\""]
        if let pathHint { lines.append("printf '%s\\n' \(Self.quote(pathHint))") }
        lines.append("exec /usr/bin/ssh " + arguments.map(Self.quote).joined(separator: " "))
        return lines.joined(separator: "\n") + "\n"
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func configFilename(_ url: URL) -> String {
        let escaped = url.path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
        return "\"" + escaped + "\""
    }
}
