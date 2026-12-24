import Foundation
import RemoteKitCore
import Testing
@testable import RemoteKitSSH

@Suite("在此開啟終端機")
struct TerminalSessionCommandTests {
    @Test func launcherPreservesShellArgumentsAndRemovesItself() async throws {
        let base = FileManager.default.temporaryDirectory
            .appending(path: "TerminalSessionCommandTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        let launcher = base.appending(path: "launcher", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: launcher, withIntermediateDirectories: false)
        let scriptFile = launcher.appending(path: "RemoteFinder.command")
        let folder = base.appending(path: "Bob's $HOME; 資料", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let remote = try RemotePath(sftpString: folder.path, platform: .posix)
        let knownHosts = base.appending(path: "app keys")
        let command = try TerminalSessionCommand(alias: "test-host", path: remote, knownHostsFiles: [knownHosts])

        // 用 printf 取代 ssh，讓測試跑過啟動檔的實際 shell 引號與清理流程。
        let printingScript = command.script.replacingOccurrences(of: "exec /usr/bin/ssh ", with: "printf '%s\\000' ")
        try Data(printingScript.utf8).write(to: scriptFile)
        let runner = SystemProcessRunner()
        let shell = URL(fileURLWithPath: "/bin/sh")
        let printed = try await runner.run(shell, arguments: [scriptFile.path], timeout: .seconds(5))
        #expect(printed.status == 0)
        #expect(printed.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) } == command.arguments)
        #expect(!FileManager.default.fileExists(atPath: launcher.path))
        #expect(command.arguments.contains("StrictHostKeyChecking=yes"))
        #expect(command.arguments.contains("UpdateHostKeys=no"))
        #expect(command.arguments.contains("CheckHostIP=no"))
        #expect(command.arguments.contains("UserKnownHostsFile=\"\(knownHosts.path)\""))

        // 在本機執行 cd，確認第二層引號會進入原始路徑。使用測試 shell，純本機操作。
        let stubShell = base.appending(path: "print-folder")
        #expect(FileManager.default.createFile(atPath: stubShell.path, contents: Data("#!/bin/sh\npwd -L\n".utf8),
                                               attributes: [.posixPermissions: 0o700]))
        let remoteCommand = try #require(command.arguments.last)
        let result = try await runner.run(shell, arguments: ["-c", "SHELL=$1; \(remoteCommand)", "sh", stubShell.path],
                                          timeout: .seconds(5))
        #expect(result.status == 0)
        #expect(result.stdoutString == folder.path + "\n")
    }

    @Test func windowsLaunchShowsNativePathAndHasNoRemoteCommand() throws {
        let path = try RemotePath(sftpString: "/C:/Users/admin/Bob's files", platform: .windows)
        let command = try TerminalSessionCommand(alias: "windows-host", path: path, knownHostsFiles: [])
        #expect(command.pathHint == "遠端資料夾：C:\\Users\\admin\\Bob's files")
        #expect(Array(command.arguments.suffix(2)) == ["--", "windows-host"])
        #expect(command.script.contains("printf '%s\\n'"))
    }

    @Test func rejectsAliasThatLooksLikeAnOption() throws {
        let path = RemotePath.root(.posix)
        #expect(throws: HostCatalogError.invalidAlias("-o")) {
            try TerminalSessionCommand(alias: "-o", path: path, knownHostsFiles: [])
        }
    }

    @Test func rejectsPathsThatCannotBeSentLosslessly() throws {
        let invalid = try #require(RemoteName(raw: Data([0xff])))
        let path = RemotePath.root(.posix).appending(invalid)
        #expect(throws: TransportError.pathNotEncodable(path.displayString)) {
            try TerminalSessionCommand(alias: "test-host", path: path, knownHostsFiles: [])
        }
    }
}
