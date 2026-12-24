import Foundation
import Testing
@testable import RemoteKitCore

@Suite("RemoteName")
struct RemoteNameTests {
    /// 「中文」的 Big5／CP950 編碼
    static let big5Chinese = Data([0xA4, 0xA4, 0xA4, 0xE5])

    @Test func utf8Name() throws {
        let name = try #require(RemoteName("中文檔名 測試.txt"))
        #expect(name.isValidUTF8)
        #expect(name.display == "中文檔名 測試.txt")
        #expect(name.raw == Data("中文檔名 測試.txt".utf8))
    }

    @Test func nonUTF8NameKeepsRawBytesAndDecodesCP950() throws {
        let raw = Self.big5Chinese + Data(".txt".utf8)
        let name = try #require(RemoteName(raw: raw))
        #expect(!name.isValidUTF8)
        #expect(name.utf8String == nil)
        #expect(name.raw == raw)
        #expect(name.display == "中文.txt")
    }

    @Test func undecodableBytesUseReplacementCharacter() throws {
        // 0xFF 在 UTF-8 與 CP950 中都不合法
        let name = try #require(RemoteName(raw: Data([0x61, 0xFF])))
        #expect(name.display.unicodeScalars.contains("\u{FFFD}"))
    }

    @Test(arguments: ["", ".", "..", "a/b", "a\u{0}b"])
    func rejectsInvalidNames(_ string: String) {
        #expect(RemoteName(string) == nil)
    }

    @Test func dotFilesAreValid() {
        #expect(RemoteName(".bashrc") != nil)
        #expect(RemoteName("...") != nil)
    }

    @Test func equalityUsesRawBytesNotUnicodeEquivalence() throws {
        // é：NFC（U+00E9）與 NFD（e + U+0301）在 Swift String 中相等，但遠端是不同檔案
        let nfc = try #require(RemoteName("caf\u{00E9}"))
        let nfd = try #require(RemoteName("cafe\u{0301}"))
        #expect("caf\u{00E9}" == "cafe\u{0301}")
        #expect(nfc != nfd)
        #expect(Set([nfc, nfd]).count == 2)
    }
}
