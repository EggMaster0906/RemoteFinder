import Foundation

/// 遠端檔名。以原始 bytes 保存，顯示時才解碼（相容 Big5 等非 UTF-8 檔名）。
///
/// 身分、去重、路徑鍵一律以 `raw` 比較：Swift `String` 會把 NFC／NFD 等價的字串視為相等，
/// 但遠端檔案系統視為不同檔案。
public struct RemoteName: Hashable, Sendable {
    public let raw: Data

    /// 驗證後建立。不接受空字串、`.`、`..`，以及含 `/` 或 NUL 的名稱。
    public init?(raw: Data) {
        guard RemoteName.isValid(raw) else { return nil }
        self.raw = raw
    }

    /// 以 UTF-8 編碼建立（使用者輸入或 UTF-8 檔名）
    public init?(_ string: String) {
        self.init(raw: Data(string.utf8))
    }

    /// 原始 bytes 是否為合法 UTF-8
    public var isValidUTF8: Bool { utf8String != nil }

    /// 嚴格 UTF-8 解碼；不合法時為 nil（不做替換）
    public var utf8String: String? {
        String(validating: raw, as: UTF8.self)
    }

    /// 顯示用字串：UTF-8 → CP950 → 以替代字元解碼
    public var display: String {
        if let s = utf8String { return s }
        if let s = String(data: raw, encoding: RemoteName.cp950) { return s }
        return String(decoding: raw, as: UTF8.self)
    }

    static let cp950 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosChineseTrad.rawValue))
    )

    static func isValid(_ raw: Data) -> Bool {
        guard !raw.isEmpty, raw != Data(".".utf8), raw != Data("..".utf8) else { return false }
        return !raw.contains(UInt8(ascii: "/")) && !raw.contains(0)
    }
}

extension RemoteName: CustomStringConvertible {
    public var description: String { display }
}
