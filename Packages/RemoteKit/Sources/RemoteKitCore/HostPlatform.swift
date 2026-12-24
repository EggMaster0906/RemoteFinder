/// 遠端主機的路徑慣例
public enum HostPlatform: String, Sendable, Hashable, Codable {
    /// `/home/user` 形式
    case posix
    /// Win32-OpenSSH 的 `/C:/Users/admin` 形式
    case windows
    /// 尚未偵測（首次 realpath 之前）
    case unknown

    /// 由 `realpath(".")` 的結果判斷平台：符合 `^/[A-Za-z]:(/|$)` 為 Windows，否則為 POSIX
    public static func detect(fromRealpath path: String) -> HostPlatform {
        let bytes = Array(path.utf8)
        guard bytes.count >= 3, bytes[0] == UInt8(ascii: "/"), bytes[2] == UInt8(ascii: ":"),
              isASCIILetter(bytes[1]) else {
            return .posix
        }
        return bytes.count == 3 || bytes[3] == UInt8(ascii: "/") ? .windows : .posix
    }

    static func isASCIILetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
    }
}
