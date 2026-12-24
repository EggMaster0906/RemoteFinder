import Testing
@testable import RemoteKitCore

@Suite("HostPlatform 偵測")
struct HostPlatformTests {
    @Test(arguments: [
        ("/C:/Users/admin", HostPlatform.windows),
        ("/C:/", .windows),
        ("/C:", .windows),
        ("/d:/data", .windows),
        ("/home/alice", .posix),
        ("/", .posix),
        ("/C:x", .posix),
        ("/1:/", .posix),
        ("/CC:/", .posix),
        ("C:/Users", .posix),
    ])
    func detect(path: String, expected: HostPlatform) {
        #expect(HostPlatform.detect(fromRealpath: path) == expected)
    }
}
