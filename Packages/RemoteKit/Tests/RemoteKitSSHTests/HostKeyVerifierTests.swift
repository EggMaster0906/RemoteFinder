import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH

/// 在暫存資料夾產生測試用 host key（只取公鑰），不使用真實 ~/.ssh
private func makeKey(_ type: String, in dir: borrowing TempDir) async throws -> HostKey {
    let file = dir.url.appendingPathComponent("key-\(UUID().uuidString)")
    let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                                                  arguments: ["-q", "-t", type, "-N", "", "-f", file.path],
                                                  timeout: .seconds(10))
    #expect(out.status == 0)
    let pub = try String(contentsOf: file.appendingPathExtension("pub"), encoding: .utf8)
    return try #require(HostKey(openSSH: pub))
}

private func profile(_ dir: borrowing TempDir, knownHosts: [URL], port: Int = 22) -> HostProfile {
    HostProfile(alias: "test-host", hostname: "192.0.2.5", user: "u", port: port,
                identityFiles: [], knownHostsFiles: knownHosts)
}

@Suite("HostKeyVerifier")
struct HostKeyVerifierTests {
    @Test func fingerprintMatchesSSHKeygen() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let pubFile = try dir.write("fp.pub", key.openSSHString + "\n")
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                                                      arguments: ["-l", "-E", "sha256", "-f", pubFile.path], timeout: .seconds(10))
        #expect(out.stdoutString.split(separator: " ")[1] == key.fingerprintSHA256)
    }

    @Test func knownPlainEntry() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "192.0.2.5 \(key.openSSHString)\nother.host \(key.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(entries.count == 1)
        #expect(HostKeyVerifier.evaluate(key, against: entries) == .known)
    }

    @Test func knownHashedEntry() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "192.0.2.5 \(key.openSSHString)\n")
        // 將 known_hosts 雜湊化（只作用於暫存檔）
        let hashed = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                                                         arguments: ["-H", "-f", kh.path], timeout: .seconds(10))
        #expect(hashed.status == 0)
        #expect(try String(contentsOf: kh, encoding: .utf8).hasPrefix("|1|"))
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(HostKeyVerifier.evaluate(key, against: entries) == .known)
    }

    @Test func nonStandardPortUsesBracketPattern() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "[192.0.2.5]:2222 \(key.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        #expect(HostKeyVerifier.evaluate(key, against: try await verifier.knownEntries(for: profile(dir, knownHosts: [kh], port: 2222))) == .known)
        // 22 port 的查詢不應命中 [host]:2222
        #expect(try await verifier.knownEntries(for: profile(dir, knownHosts: [kh], port: 22)).isEmpty)
    }

    @Test func mismatchSameTypeDifferentKey() async throws {
        let dir = try TempDir()
        let stored = try await makeKey("ed25519", in: dir)
        let offered = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "192.0.2.5 \(stored.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(HostKeyVerifier.evaluate(offered, against: entries) == .mismatch)
    }

    @Test func mismatchWinsEvenIfOtherTypeMatches() async throws {
        let dir = try TempDir()
        let storedEd = try await makeKey("ed25519", in: dir)
        let offered = try await makeKey("ed25519", in: dir)
        let ecdsa = try await makeKey("ecdsa", in: dir)
        let kh = try dir.write("known_hosts", "192.0.2.5 \(storedEd.openSSHString)\n192.0.2.5 \(ecdsa.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        #expect(HostKeyVerifier.evaluate(offered, against: try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))) == .mismatch)
    }

    @Test func onlyOtherTypesIsUnknownWithWarning() async throws {
        let dir = try TempDir()
        let offered = try await makeKey("ed25519", in: dir)
        let ecdsa = try await makeKey("ecdsa", in: dir)
        let rsa = try await makeKey("rsa", in: dir)
        let kh = try dir.write("known_hosts", "192.0.2.5 \(rsa.openSSHString)\n192.0.2.5 \(ecdsa.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(HostKeyVerifier.evaluate(offered, against: entries) == .unknown(otherKnownTypes: ["ecdsa-sha2-nistp256", "ssh-rsa"]))
    }

    @Test func noRecordIsUnknown() async throws {
        let dir = try TempDir()
        let offered = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(HostKeyVerifier.evaluate(offered, against: entries) == .unknown(otherKnownTypes: []))
    }

    @Test func revokedKeyIsRejected() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let kh = try dir.write("known_hosts", "@revoked * \(key.openSSHString)\n192.0.2.5 \(key.openSSHString)\n")
        let verifier = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent("app/known_hosts"), homeDirectory: dir.url)
        let entries = try await verifier.knownEntries(for: profile(dir, knownHosts: [kh]))
        #expect(HostKeyVerifier.evaluate(key, against: entries) == .revoked)
    }

    @Test func trustWritesAppStoreThenKnown() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let userKH = try dir.write("ssh/known_hosts", "")
        let store = dir.url.appendingPathComponent("Application Support/RemoteFinder/known_hosts")
        let verifier = HostKeyVerifier(appTrustStore: store, homeDirectory: dir.url)
        let p = profile(dir, knownHosts: [userKH], port: 2222)
        let challenge = HostKeyChallenge(alias: p.alias, hostPattern: HostKeyVerifier.hostPattern(hostname: p.hostname, port: p.port),
                                         key: key, otherKnownTypes: [])
        try verifier.trust(challenge, knownHostsFiles: p.knownHostsFiles)
        #expect(try String(contentsOf: store, encoding: .utf8) == "[192.0.2.5]:2222 \(key.openSSHString)\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: store.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        // 使用者 known_hosts 未被修改
        #expect(try Data(contentsOf: userKH).isEmpty)
        let entries = try await verifier.knownEntries(for: p)
        #expect(entries.map(\.source) == [store])
        #expect(HostKeyVerifier.evaluate(key, against: entries) == .known)
    }

    @Test func refusesToWriteUnderSSHDirectory() async throws {
        let dir = try TempDir()
        let key = try await makeKey("ed25519", in: dir)
        let challenge = HostKeyChallenge(alias: "a", hostPattern: "h", key: key, otherKnownTypes: [])
        let underSSH = HostKeyVerifier(appTrustStore: dir.url.appendingPathComponent(".ssh/known_hosts"), homeDirectory: dir.url)
        #expect(throws: HostKeyError.self) { try underSSH.trust(challenge) }
        #expect(!FileManager.default.fileExists(atPath: dir.url.appendingPathComponent(".ssh").path))

        let userFile = try dir.write("elsewhere/known_hosts", "")
        let sameAsUser = HostKeyVerifier(appTrustStore: userFile, homeDirectory: dir.url)
        #expect(throws: HostKeyError.refusedToWrite(path: userFile.path)) { try sameAsUser.trust(challenge, knownHostsFiles: [userFile]) }
    }

    @Test func errorMessagesAreTraditionalChinese() throws {
        let key = try #require(HostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKb0v5Q3m5m7I1Yb3P2YkJk6xH3o0z0Jm7N2wq1c0d3e"))
        let unknown = HostKeyError.unknown(.init(alias: "windows-host", hostPattern: "h", key: key, otherKnownTypes: ["ssh-rsa"]))
        #expect(unknown.localizedDescription.contains("此主機已有其他類型的已知金鑰"))
        #expect(HostKeyError.mismatch(alias: "windows-host", key: key).localizedDescription.contains("不符"))
    }

    @Test func parseLookupIgnoresCommentsAndUnknownMarkers() {
        let text = """
        # Host 192.0.2.5 found: line 1
        192.0.2.5 ssh-ed25519 AAAA
        @cert-authority *.example ssh-ed25519 BBBB
        @weird x ssh-ed25519 CCCC
        """
        let entries = HostKeyVerifier.parseLookup(text, source: URL(fileURLWithPath: "/x"))
        #expect(entries.map(\.key.base64) == ["AAAA", "BBBB"])
        #expect(entries.map(\.marker) == [nil, .certAuthority])
    }
}
