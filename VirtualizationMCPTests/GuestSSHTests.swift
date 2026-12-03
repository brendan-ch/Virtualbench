import XCTest

@MainActor
final class GuestSSHLeaseTests: XCTestCase {
    func testFindsLeaseByMAC() {
        let text = """
        {
            name=BrendanlMachine
            ip_address=192.168.64.12
            hw_address=1,a2:9a:cf:d4:54:1f
            identifier=1,a2:9a:cf:d4:54:1f
            lease=0x6abe1a83
        }
        {
            name=agent-vm
            ip_address=192.168.64.3
            hw_address=1,d6:a7:58:01:02:03
            identifier=1,d6:a7:58:01:02:03
            lease=0x6abe1a90
        }
        """
        XCTAssertEqual(GuestSSH.leaseIPAddress(forMAC: "d6:a7:58:01:02:03",
                                               leasesText: text),
                       "192.168.64.3")
    }

    func testNormalizesSingleDigitHexAndPicksFreshestLease() {
        let text = """
        {
            name=old
            ip_address=192.168.64.2
            hw_address=1,d6:a7:58:1:2:3
            identifier=1,d6:a7:58:1:2:3
            lease=0x10
        }
        {
            name=new
            ip_address=192.168.64.9
            hw_address=1,D6:A7:58:01:02:03
            identifier=1,D6:A7:58:01:02:03
            lease=0x20
        }
        """
        XCTAssertEqual(GuestSSH.leaseIPAddress(forMAC: "d6:a7:58:01:02:03",
                                               leasesText: text),
                       "192.168.64.9")
    }

    func testUnknownMACReturnsNil() {
        let text = "{\n ip_address=192.168.64.5\n hw_address=1,aa:bb:cc:dd:ee:ff\n}\n"
        XCTAssertNil(GuestSSH.leaseIPAddress(forMAC: "d6:a7:58:01:02:03",
                                             leasesText: text))
    }

    func testIgnoresNonEthernetHardwareAddresses() {
        let text = """
        {
            name=ubuntu
            ip_address=192.168.64.10
            hw_address=ff,f1:f5:dd:7f:0:2:0:0:ab:11:71:d5:88:a9:fc:87:9f:45
            identifier=ff,f1:f5:dd:7f:0:2:0:0:ab:11:71:d5:88:a9:fc:87:9f:45
            lease=0x6abe1a83
        }
        """
        XCTAssertNil(GuestSSH.leaseIPAddress(forMAC: "d6:a7:58:01:02:03",
                                             leasesText: text))
    }

    func testMACAddressIsDeterministicPerState() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-mac-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("source.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1024)
        let image = try store.createImage(name: "img", diskSourceURL: source)
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)

        let mac = VMConfigurationBuilder.guestMACAddressString(for: state)
        XCTAssertEqual(mac.count, 17)
        XCTAssertTrue(mac.hasPrefix("d6:a7:58:"))
        XCTAssertEqual(mac, VMConfigurationBuilder.guestMACAddressString(for: state))
    }
}

@MainActor
final class GuestSSHInvocationTests: XCTestCase {
    private func keyMaterial(askpass: Bool) -> SSHKeyMaterial {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-ssh-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SSHKeyMaterial(privateKeyURL: directory.appendingPathComponent("id_ed25519"),
                              publicKeyURL: directory.appendingPathComponent("id_ed25519.pub"),
                              knownHostsURL: directory.appendingPathComponent("known_hosts"),
                              askpassURL: askpass
                                  ? directory.appendingPathComponent("askpass.sh") : nil)
    }

    func testArgumentsUseKeyAndKnownHosts() throws {
        let keys = keyMaterial(askpass: false)
        let arguments = GuestSSH.buildArguments(user: "agent", host: "192.168.64.3",
                                                command: "uname -a", keys: keys)
        XCTAssertEqual(arguments.first, "/usr/bin/ssh")
        XCTAssertTrue(arguments.contains("-F"))
        XCTAssertTrue(arguments.contains("/dev/null"))
        XCTAssertTrue(arguments.contains(where: { $0.contains(keys.knownHostsURL.path) }))
        XCTAssertTrue(arguments.contains("-i"))
        XCTAssertTrue(arguments.contains(keys.privateKeyURL.path))
        XCTAssertTrue(arguments.contains("agent@192.168.64.3"))
        XCTAssertEqual(arguments.last, "uname -a")
        XCTAssertFalse(arguments.contains("BatchMode=yes") && arguments.contains("BatchMode=no"))
        XCTAssertTrue(arguments.contains("BatchMode=yes"))
    }

    func testPasswordModeOmitsBatchModeAndSetsAskpassEnvironment() throws {
        let keys = keyMaterial(askpass: true)
        let arguments = GuestSSH.buildArguments(user: "agent", host: "192.168.64.3",
                                                command: "id", keys: keys)
        XCTAssertFalse(arguments.contains("BatchMode=yes"))

        let environment = GuestSSH.buildEnvironment(password: "secret")
        XCTAssertNil(environment["SSH_ASKPASS"])
        XCTAssertNil(environment["SSH_ASKPASS_REQUIRE"])
        XCTAssertEqual(environment["VMCP_PASSWORD"], "secret")
        XCTAssertNil(environment["SSH_AUTH_SOCK"])
    }

    func testEnvironmentStripsInheritedAskpassVariables() {
        var inherited = ProcessInfo.processInfo.environment
        inherited["SSH_ASKPASS"] = "/tmp/legacy-askpass.sh"
        inherited["SSH_ASKPASS_REQUIRE"] = "force"
        let stripped = GuestSSH.buildEnvironment(password: nil, inherited: inherited)
        XCTAssertNil(stripped["SSH_ASKPASS"])
        XCTAssertNil(stripped["SSH_ASKPASS_REQUIRE"])
        XCTAssertNil(stripped["VMCP_PASSWORD"])
    }

    func testExecuteCapturesOutputAndExitCode() async throws {
        let outcome = try await GuestSSH.execute(arguments: ["/bin/echo", "hello-vmcp"],
                                                 environment: [:],
                                                 timeout: 10)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertEqual(String(decoding: outcome.stdout, as: UTF8.self), "hello-vmcp\n")
        XCTAssertTrue(outcome.stderr.isEmpty)
        XCTAssertFalse(outcome.timedOut)
    }

    func testPasswordCommandScriptQuotesEveryArgument() {
        let script = GuestSSH.passwordCommandScript(
            arguments: ["/usr/bin/ssh", "-F", "/dev/null", "-i", "/tmp/my key/id",
                        "agent@192.168.64.15", "echo it's here"])
        XCTAssertTrue(script.hasPrefix("exec '/usr/bin/ssh'"))
        XCTAssertTrue(script.contains("'-F' '/dev/null'"))
        XCTAssertTrue(script.contains("'/tmp/my key/id'"))
        XCTAssertTrue(script.contains("'echo it'\\''s here'"))
    }

    func testPasswordExpectScriptSpawnsThroughSystemBinaries() {
        let script = GuestSSH.passwordExpectScript(
            commandScriptPath: "/tmp/vmcp-ssh-x/ssh-command.sh")
        XCTAssertTrue(script.contains("spawn /bin/sh {/tmp/vmcp-ssh-x/ssh-command.sh}"))
        XCTAssertTrue(script.contains("info exists env(VMCP_PASSWORD)"))
        XCTAssertTrue(script.contains("exit [lindex $result 3]"))
        XCTAssertFalse(script.contains("askpass"))
    }

    func testPasswordExpectScriptQuotesBracesInPaths() {
        let script = GuestSSH.passwordExpectScript(
            commandScriptPath: "/tmp/br{ac}e/ssh-command.sh")
        XCTAssertTrue(script.contains("{/tmp/br\\{ac\\}e/ssh-command.sh}"))
    }

    func testExecuteWithPasswordRunsThroughExpect() async throws {
        var environment = ProcessInfo.processInfo.environment
        environment["VMCP_PASSWORD"] = "unused"
        let outcome = try await GuestSSH.executeWithPassword(
            arguments: ["/bin/echo", "expect-vmcp"],
            environment: environment,
            timeout: 10)
        XCTAssertEqual(outcome.exitCode, 0)
        XCTAssertTrue(String(decoding: outcome.stdout, as: UTF8.self)
            .contains("expect-vmcp"))
    }

    func testExecuteReportsNonZeroExitCodes() async throws {
        let outcome = try await GuestSSH.execute(
            arguments: ["/bin/sh", "-c", "echo to-stderr >&2; exit 7"],
            environment: [:], timeout: 10)
        XCTAssertEqual(outcome.exitCode, 7)
        XCTAssertEqual(String(decoding: outcome.stderr, as: UTF8.self), "to-stderr\n")
    }

    func testExecuteTimesOutAndKillsTheProcess() async throws {
        let start = Date()
        let outcome = try await GuestSSH.execute(arguments: ["/bin/sleep", "30"],
                                                 environment: [:],
                                                 timeout: 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        XCTAssertTrue(outcome.timedOut)
    }

    func testSudoCommandPasswordlessPath() {
        let command = GuestSSH.sudoCommand(command: "whoami", password: nil)
        XCTAssertEqual(command, "sudo -n sh -c 'whoami'")
    }

    func testSudoCommandPasswordPathInstallsPasswordlessDropIn() {
        let command = GuestSSH.sudoCommand(command: "whoami", password: "s3cret")
        XCTAssertTrue(command.hasPrefix("printf '%s\\n' 's3cret' | sudo -S -p '' sh -c '"))
        XCTAssertTrue(command.contains("/etc/sudoers.d/vmcp-agent"))
        XCTAssertTrue(command.contains("agent ALL=(ALL) NOPASSWD: ALL"))
        XCTAssertTrue(command.hasSuffix("whoami'"))
    }

    func testSudoCommandEscapesSingleQuotes() {
        let command = GuestSSH.sudoCommand(command: "echo 'a b' && id", password: nil)
        XCTAssertEqual(command, "sudo -n sh -c 'echo '\\''a b'\\'' && id'")
        let passworded = GuestSSH.sudoCommand(command: "echo 'x'", password: "p'w")
        XCTAssertTrue(passworded.contains("printf '%s\\n' 'p'\\''w'"))
    }

    func testSudoNeedsPasswordDetectsSudoRefusal() {
        XCTAssertTrue(GuestSSH.sudoNeedsPassword(
            "sudo: a password is required\nsudo: unable to initialize policy plugin"))
        XCTAssertFalse(GuestSSH.sudoNeedsPassword("some other failure"))
    }
}

@MainActor
final class GuestCredentialsTests: XCTestCase {
    func testPasswordIsGeneratedOnceAndPersisted() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-creds-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = GuestCredentialsStore(baseDirectory: base)

        let first = try store.password()
        XCTAssertEqual(first.count, 28)
        XCTAssertEqual(first, first.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertFalse(first.contains("'"))
        XCTAssertEqual(first, first.filter { $0.isLetter || $0.isNumber })

        let reloaded = GuestCredentialsStore(baseDirectory: base)
        XCTAssertEqual(try reloaded.password(), first)

        let persisted = try String(contentsOf: base.appendingPathComponent("Guest/password"),
                                   encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(persisted, first)
    }

    func testGuestAccountConstants() {
        XCTAssertEqual(GuestCredentialsStore.guestUsername, "agent")
        XCTAssertFalse(GuestCredentialsStore.guestFullName.isEmpty)
    }
}
