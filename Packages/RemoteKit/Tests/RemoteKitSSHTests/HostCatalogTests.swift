import Foundation
import Testing
@testable import RemoteKitCore
@testable import RemoteKitSSH

@Suite("HostCatalog：alias 掃描")
struct HostCatalogAliasTests {
    @Test func scansHostsIncludesAndSkipsWildcards() throws {
        let dir = try TempDir()
        try dir.write("config", """
        # 註解
        Host linux-host
          HostName 192.0.2.10
        Host=windows-host
        Host *.example.com !bad web?
        Host alpha beta "quoted alias" # 行尾註解
        Include conf.d/*.conf
        Include ~/missing/*.conf
        Match host foo
          User x
        HOST alpha
        """)
        try dir.write("conf.d/a.conf", "Host included-one\nInclude ../config\n")
        try dir.write("conf.d/b.conf", "  host   lower-case\n")
        let catalog = HostCatalog(configFile: dir.url.appendingPathComponent("config"), explicitConfigFile: nil,
                                  sshDirectory: dir.url, homeDirectory: dir.url, runner: StubRunner { _ in .ok("") })
        #expect(catalog.aliases() == ["linux-host", "windows-host", "alpha", "beta", "quoted alias", "included-one", "lower-case"])
    }

    @Test func includeWithAbsolutePathAndTilde() throws {
        let dir = try TempDir()
        try dir.write("home/extra.conf", "Host from-tilde\n")
        try dir.write("abs.conf", "Host from-absolute\n")
        try dir.write("ssh/config", "Include ~/extra.conf \(dir.url.appendingPathComponent("abs.conf").path)\n")
        let catalog = HostCatalog(configFile: dir.url.appendingPathComponent("ssh/config"), explicitConfigFile: nil,
                                  sshDirectory: dir.url.appendingPathComponent("ssh"),
                                  homeDirectory: dir.url.appendingPathComponent("home"), runner: StubRunner { _ in .ok("") })
        #expect(catalog.aliases() == ["from-tilde", "from-absolute"])
    }

    @Test func missingConfigReturnsEmpty() throws {
        let dir = try TempDir()
        let catalog = HostCatalog(configFile: dir.url.appendingPathComponent("nope"), explicitConfigFile: nil,
                                  sshDirectory: dir.url, homeDirectory: dir.url, runner: StubRunner { _ in .ok("") })
        #expect(catalog.aliases().isEmpty)
    }

    @Test func tokenizer() {
        #expect(HostCatalog.tokenize(#"a "b c"  d # e"#) == ["a", "b c", "d"])
        #expect(HostCatalog.splitDirective("Host = x y")! == ("host", ["x", "y"]))
        #expect(HostCatalog.splitDirective("   # c") == nil)
    }
}

@Suite("HostCatalog：ssh -G")
struct HostCatalogResolveTests {
    static let output = """
    user alice
    hostname 192.0.2.10
    port 22
    identityfile ~/.ssh/id_rsa
    identityfile ~/.ssh/example_ed25519
    identityfile ~/.ssh/example_ed25519
    userknownhostsfile ~/.ssh/known_hosts ~/.ssh/known_hosts2
    hostkeyalgorithms ssh-ed25519,rsa-sha2-512
    """

    @Test func parsesAndFiltersExistingFiles() throws {
        let home = URL(fileURLWithPath: "/fake-home")
        let catalog = HostCatalog(configFile: home, explicitConfigFile: nil, sshDirectory: home,
                                  homeDirectory: home, runner: StubRunner { _ in .ok("") })
        let existing: Set<String> = ["/fake-home/.ssh/example_ed25519", "/fake-home/.ssh/known_hosts"]
        let profile = try catalog.parseResolved(Self.output, alias: "linux-host") { existing.contains($0) }
        #expect(profile.alias == "linux-host")
        #expect(profile.hostname == "192.0.2.10")
        #expect(profile.user == "alice")
        #expect(profile.port == 22)
        #expect(profile.identityFiles.map(\.path) == ["/fake-home/.ssh/example_ed25519"])
        #expect(profile.knownHostsFiles.map(\.path) == ["/fake-home/.ssh/known_hosts"])
        #expect(profile.platform == .unknown)
    }

    @Test func missingFieldThrows() throws {
        let catalog = HostCatalog.explicit(configFile: URL(fileURLWithPath: "/x"), runner: StubRunner { _ in .ok("") })
        #expect(throws: HostCatalogError.missingField(alias: "a", field: "port")) {
            try catalog.parseResolved("user u\nhostname h\n", alias: "a") { _ in true }
        }
    }

    @Test func passesExplicitConfigAndAlias() async throws {
        let runner = StubRunner { _ in .ok("user u\nhostname h\nport 2222\n") }
        let catalog = HostCatalog.explicit(configFile: URL(fileURLWithPath: "/tmp/test_config"), runner: runner)
        let profile = try await catalog.resolve("remotefinder-docker")
        #expect(profile.port == 2222)
        #expect(runner.calls.withLock { $0 } == [
            .init(executable: "/usr/bin/ssh", arguments: ["-F", "/tmp/test_config", "-G", "remotefinder-docker"]),
        ])
    }

    @Test func userCatalogDoesNotPassF() async throws {
        let runner = StubRunner { _ in .ok("user u\nhostname h\nport 22\n") }
        _ = try await HostCatalog.user(runner: runner).resolve("linux-host")
        #expect(runner.calls.withLock { $0.first?.arguments } == ["-G", "linux-host"])
    }

    @Test func failureDoesNotFallBack() async throws {
        let runner = StubRunner { _ in ProcessOutput(status: 255, stdout: Data(), stderr: Data("bad config\n".utf8)) }
        let catalog = HostCatalog.explicit(configFile: URL(fileURLWithPath: "/x"), runner: runner)
        await #expect(throws: HostCatalogError.sshConfigFailed(alias: "a", status: 255, message: "bad config")) {
            try await catalog.resolve("a")
        }
    }

    @Test(arguments: ["-oProxyCommand=touch /tmp/pwned", "", "a b", "a\nb"])
    func rejectsDangerousAlias(_ alias: String) async throws {
        let runner = StubRunner { _ in .ok("") }
        let catalog = HostCatalog.explicit(configFile: URL(fileURLWithPath: "/x"), runner: runner)
        await #expect(throws: HostCatalogError.invalidAlias(alias)) { try await catalog.resolve(alias) }
        #expect(runner.calls.withLock { $0.isEmpty })
    }

    /// 以真實的 /usr/bin/ssh -G -F 解析 fixture（-F 會忽略系統設定，不讀 ~/.ssh/config）
    @Test func realSSHWithFixtureConfig() async throws {
        let dir = try TempDir()
        let key = try dir.write("keys/test_ed25519", "not a real key")
        let known = try dir.write("keys/known_hosts", "")
        let config = try dir.write("config", """
        Host fixture-host
          HostName 192.0.2.10
          Port 2200
          User tester
          IdentityFile \(key.path)
          IdentityFile \(dir.url.path)/keys/missing_key
          UserKnownHostsFile \(known.path)
        """)
        let profile = try await HostCatalog.explicit(configFile: config).resolve("fixture-host")
        #expect(profile.hostname == "192.0.2.10")
        #expect(profile.port == 2200)
        #expect(profile.user == "tester")
        #expect(profile.identityFiles.map(\.lastPathComponent) == ["test_ed25519"])
        #expect(profile.knownHostsFiles.map(\.lastPathComponent) == ["known_hosts"])
    }
}

@Suite("SystemProcessRunner")
struct SystemProcessRunnerTests {
    @Test func capturesOutputAndStatus() async throws {
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/sh"),
                                                      arguments: ["-c", "echo hello; echo oops >&2; exit 3"],
                                                      timeout: .seconds(5))
        #expect(out.status == 3)
        #expect(out.stdoutString == "hello\n")
        #expect(out.stderrString == "oops\n")
    }

    /// 超過 pipe 緩衝區（64 KiB）的輸出。注意：測試執行器忽略 SIGPIPE 且子程序會繼承，
    /// 不能用 `yes | head` 這類依賴 SIGPIPE 結束的指令。
    @Test func largeOutputDoesNotDeadlock() async throws {
        let out = try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/sh"),
                                                      arguments: ["-c", "head -c 300000 /dev/zero"],
                                                      timeout: .seconds(10))
        #expect(out.stdout.count == 300_000)
    }

    @Test func timesOut() async throws {
        await #expect(throws: ProcessRunnerError.timedOut(executable: "sleep")) {
            try await SystemProcessRunner().run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"],
                                                timeout: .milliseconds(200))
        }
    }
}
