import Foundation
import Testing
@testable import RemoteKitCore

private func name(_ s: String) -> RemoteName { RemoteName(s)! }

@Suite("RemotePath：POSIX")
struct RemotePathPOSIXTests {
    @Test func root() {
        let root = RemotePath.root(.posix)
        #expect(root.isRoot)
        #expect(root.parent == nil)
        #expect(root.sftpString == "/")
        #expect(root.displayString == "/")
        #expect(root.lastComponent == nil)
    }

    @Test func appendingAndParent() {
        let home = RemotePath.root(.posix).appending(name("home")).appending(name("alice"))
        #expect(home.sftpString == "/home/alice")
        #expect(home.displayString == "/home/alice")
        #expect(home.parent?.sftpString == "/home")
        #expect(home.parent?.parent?.isRoot == true)
        #expect(home.lastComponent == name("alice"))
        #expect(!home.isRoot)
    }

    @Test func parseNormalizes() throws {
        let p = try RemotePath(sftpString: "//home/./alice/../tester//data/", platform: .posix)
        #expect(p.components == [name("home"), name("tester"), name("data")])
        #expect(p.sftpString == "/home/tester/data")
        // .. 不會超出根目錄
        #expect(try RemotePath(sftpString: "/../..", platform: .posix).isRoot)
    }

    @Test func parseRejectsRelative() {
        #expect(throws: RemotePathError.notAbsolute("home/x")) {
            try RemotePath(sftpString: "home/x", platform: .posix)
        }
        #expect(throws: RemotePathError.empty) {
            try RemotePath(sftpString: "", platform: .posix)
        }
    }

    @Test func roundTripThroughSFTPString() throws {
        let p = RemotePath.root(.posix).appending([name("tmp"), name("中文檔名 測試.txt")])
        #expect(try RemotePath(sftpString: p.sftpString!, platform: .posix) == p)
    }

    @Test func nonUTF8ComponentHasBytesButNoString() throws {
        let big5 = try #require(RemoteName(raw: Data([0xA4, 0xA4, 0xA4, 0xE5])))
        let p = RemotePath.root(.posix).appending(name("tmp")).appending(big5)
        #expect(p.sftpString == nil)
        #expect(p.sftpBytes == Data("/tmp/".utf8) + Data([0xA4, 0xA4, 0xA4, 0xE5]))
        #expect(p.displayString == "/tmp/中文")
        #expect(try RemotePath(sftpBytes: p.sftpBytes, platform: .posix) == p)
    }
}

@Suite("RemotePath：Windows")
struct RemotePathWindowsTests {
    @Test func parseHome() throws {
        let p = try RemotePath(sftpString: "/C:/Users/admin", platform: .windows)
        #expect(p.components == [name("C:"), name("Users"), name("admin")])
        #expect(p.windowsDrive == name("C:"))
        #expect(p.sftpString == "/C:/Users/admin")
        #expect(p.displayString == "C:\\Users\\admin")
    }

    @Test func driveOnlyKeepsTrailingSlash() throws {
        for input in ["/C:", "/C:/"] {
            let p = try RemotePath(sftpString: input, platform: .windows)
            #expect(p.components == [name("C:")])
            #expect(p.sftpString == "/C:/")
            #expect(p.displayString == "C:\\")
        }
    }

    @Test func rootListsDrives() {
        let root = RemotePath.root(.windows)
        #expect(root.isRoot)
        #expect(root.sftpString == "/")
        #expect(root.windowsDrive == nil)
        let d = root.appending(name("D:"))
        #expect(d.sftpString == "/D:/")
        #expect(d.parent == root)
    }

    @Test func parentOfDriveIsRoot() throws {
        let p = try RemotePath(sftpString: "/C:/Users", platform: .windows)
        #expect(p.parent?.sftpString == "/C:/")
        #expect(p.parent?.parent?.isRoot == true)
    }

    @Test func rejectsNonDriveFirstComponent() {
        #expect(throws: RemotePathError.invalidWindowsDrive("/Users/admin")) {
            try RemotePath(sftpString: "/Users/admin", platform: .windows)
        }
    }

    @Test(arguments: ["C:\\Users\\admin", "C:/Users/admin", "/C:/Users/admin", "  c:\\Users\\admin\\  "])
    func userInputVariants(_ input: String) throws {
        let p = try RemotePath(userInput: input, platform: .windows)
        #expect(p.components.count == 3)
        #expect(p.components.dropFirst().map(\.display) == ["Users", "admin"])
    }

    @Test func pathsOnDifferentPlatformsAreDifferent() {
        #expect(RemotePath.root(.windows) != RemotePath.root(.posix))
    }
}

@Suite("RemotePath：currentDirectory")
struct RemotePathCurrentDirectoryTests {
    @Test func currentDirectory() {
        let cwd = RemotePath.currentDirectory
        #expect(cwd.isCurrentDirectory)
        #expect(!cwd.isRoot)
        #expect(cwd.platform == .unknown)
        #expect(cwd.sftpString == ".")
        #expect(cwd.parent == nil)
        #expect(cwd != RemotePath.root(.unknown))
    }
}

@Suite("RemoteItem")
struct RemoteItemTests {
    @Test(arguments: [
        (UInt32(0o040755), RemoteItem.Kind.directory),
        (0o100644, .file),
        (0o120777, .symlink),
        (0o020666, .other),
        (0o40700, .directory),  // Win32-OpenSSH 的合成值
    ])
    func kindFromMode(mode: UInt32, kind: RemoteItem.Kind) {
        #expect(RemoteItem.Kind(mode: mode) == kind)
    }

    @Test func identityIsPath() throws {
        let path = try RemotePath(sftpString: "/tmp/a.txt", platform: .posix)
        let item = RemoteItem(path: path, kind: .file, size: 3, modified: nil, permissions: 0o100644)
        #expect(item.id == path)
        #expect(item.name == name("a.txt"))
    }
}

@Suite("複製遠端路徑")
struct RemotePathClipboardTests {
    @Test func nativeAndQualifiedPaths() throws {
        let posix = try RemotePath(sftpString: "/home/u/新 資料", platform: .posix)
        let windows = try RemotePath(sftpString: "/C:/Users/admin/新 資料", platform: .windows)
        #expect(posix.clipboardString() == "/home/u/新 資料")
        #expect(posix.clipboardString(hostAlias: "linux-host") == "linux-host:/home/u/新 資料")
        #expect(windows.clipboardString() == "C:\\Users\\admin\\新 資料")
        #expect(windows.clipboardString(hostAlias: "windows-host") == "windows-host:/C:/Users/admin/新 資料")
        #expect(RemotePath.currentDirectory.clipboardString() == nil)
        let invalid = try #require(RemoteName(raw: Data([0xff])))
        #expect(RemotePath.root(.posix).appending(invalid).clipboardString() == nil)
    }
}
