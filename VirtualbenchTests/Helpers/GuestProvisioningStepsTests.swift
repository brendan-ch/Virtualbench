import XCTest

/// The pure shell builders for the post-setup steps: exact command and
/// probe strings, elevation requirements, and ordering.
@MainActor
final class GuestProvisioningStepsTests: XCTestCase {
    private func steps(publicKey: String = "ssh-ed25519 AAAA KEYBODY VirtualizationMCP",
                      guestUsername: String = "agent",
                      grownBaseStorage: Bool = false) -> [GuestProvisioningStep] {
        GuestProvisioningSteps.all(
            state: VMStateEntity(name: "s", imageID: UUID(), cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296,
                                 baseStorageSizeBytes: grownBaseStorage ? 1 : nil,
                                 machineIdentifierData: Data()),
            publicKey: publicKey,
            guestUsername: guestUsername)
    }

    func testAllReturnsStepsInDependencyOrder() {
        XCTAssertEqual(steps().map { $0.id }, GuestProvisioningSteps.allIDs)
        XCTAssertEqual(GuestProvisioningSteps.allIDs.first, "ssh-key")
        XCTAssertEqual(GuestProvisioningSteps.allIDs.last, "session-hygiene")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[1], "sudo-drop-in")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[2], "mount-exchange")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[3], "tcc-capture")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[4], "tcc-automation")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[5], "automation-mode")
        XCTAssertEqual(GuestProvisioningSteps.allIDs[6], "screen-sharing")
    }

    func testFlavorVersionBumpedSoProvisionedStatesRerun() {
        XCTAssertEqual(GuestProvisioningSteps.flavorVersion, 5)
    }

    /// The grow step exists only for states that requested a base-storage
    /// resize — no partition surgery is ever run unprompted — and runs
    /// last, after every faster probe.
    func testGrowBootDiskStepOnlyForGrownStatesAndLast() {
        XCTAssertEqual(steps().map { $0.id }, GuestProvisioningSteps.allIDs)
        XCTAssertFalse(steps().map { $0.id }.contains("grow-boot-disk"))

        let grown = steps(grownBaseStorage: true)
        XCTAssertEqual(grown.map { $0.id },
                       GuestProvisioningSteps.allIDs + ["grow-boot-disk"])
        XCTAssertEqual(grown.last?.id, "grow-boot-disk")
    }

    /// Verified live on a macOS 27.2 guest with a pending 96 GiB growth:
    /// the repairDisk prompt is answered via stdin, the recovery erase is
    /// guarded by its partition type, and the container grows into the
    /// freed space.
    func testGrowBootDiskStepCommandAndCheck() {
        let step = GuestProvisioningSteps.growBootDisk()
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.contains("printf Y | diskutil repairDisk disk0"))
        XCTAssertTrue(step.command.contains(
            "diskutil info disk0s3 2>/dev/null | grep -q Apple_APFS_Recovery"))
        XCTAssertTrue(step.command.contains("diskutil eraseVolume free free disk0s3"))
        XCTAssertTrue(step.command.contains("diskutil apfs resizeContainer disk0s2 0"))
        XCTAssertTrue(step.check.contains("gpt show disk0"))
        XCTAssertTrue(step.check.contains("NF == 2 && $2 > 2097152"))
        XCTAssertEqual(step.failureHint, GuestProvisioningSteps.hint(for: "grow-boot-disk"))
    }

    /// The Exchange mount cannot be a bake-once step: a macOS guest never
    /// auto-mounts the virtiofs share and a mount does not survive a guest
    /// reboot, so the check must probe the live mount state (the run
    /// re-probes every step on every start) and the command must mount
    /// only when the share is not visible yet.
    func testMountExchangeStepIsElevatedIdempotentAndProbesTheLiveMount() {
        let step = GuestProvisioningSteps.mountExchange()
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.hasPrefix("[ -d /Volumes/vmex/Exchange ] || "),
                      "an already-mounted share must short-circuit instead of failing")
        XCTAssertTrue(step.command.contains("mkdir -p /Volumes/vmex"))
        XCTAssertTrue(step.command.contains("/sbin/mount_virtiofs vmex /Volumes/vmex"))
        XCTAssertEqual(step.check, "test -d /Volumes/vmex/Exchange")
        XCTAssertTrue(step.failureHint.contains("recovery boot"))
    }

    func testSSHKeyStepRunsUnprivilegedAndIsIdempotent() {
        let key = "ssh-ed25519 AAAA KEYBODY VirtualizationMCP"
        let step = GuestProvisioningSteps.sshKey(publicKey: key)
        XCTAssertFalse(step.requiresElevation)
        XCTAssertTrue(step.command.contains("grep -qF '\(key)'"))
        XCTAssertTrue(step.command.contains("|| echo '\(key)' >> ~/.ssh/authorized_keys"))
        XCTAssertTrue(step.check.contains("grep -qF '\(key)'"))
    }

    func testSudoStepInstallsTheDropInElevated() {
        let step = GuestProvisioningSteps.sudoDropIn(guestUsername: "agent")
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.contains("if [ ! -f /etc/sudoers.d/vmcp-agent ]"))
        XCTAssertTrue(step.command.contains("'agent ALL=(ALL) NOPASSWD: ALL'"))
        XCTAssertTrue(step.command.contains("chmod 0440 /etc/sudoers.d/vmcp-agent"))
        XCTAssertEqual(step.check, "test -f /etc/sudoers.d/vmcp-agent")
    }

    func testTCCCaptureStepBakesScreenRecordingForSSHIdentities() {
        let step = GuestProvisioningSteps.tccCapture(guestUsername: "agent")
        XCTAssertTrue(step.requiresElevation)
        let systemDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let userDB = "/Users/agent/Library/Application Support/com.apple.TCC/TCC.db"
        XCTAssertTrue(step.command.contains("/usr/bin/sqlite3 \"\(systemDB)\""))
        XCTAssertTrue(step.command.contains("/usr/bin/sqlite3 \"\(userDB)\""))
        for client in ["com.apple.sshd-session", "/usr/libexec/sshd-keygen-wrapper"] {
            XCTAssertTrue(step.command.contains(
                "'kTCCServiceScreenCapture', '\(client)'"))
            XCTAssertTrue(step.command.contains(
                "'kTCCServicePostEvent', '\(client)'"))
            XCTAssertTrue(step.command.contains(
                "'kTCCServiceAppleEvents', '\(client)'"))
            XCTAssertTrue(step.command.contains("'com.apple.systemevents'"))
        }
        XCTAssertTrue(step.command.contains("INSERT OR REPLACE INTO access"))
        XCTAssertTrue(step.command.contains("boot_uuid, last_reminded"))
        XCTAssertTrue(step.command.contains("'UNUSED', CAST(strftime('%s','now') AS INTEGER))"))
        XCTAssertTrue(step.command.contains("/usr/bin/pgrep -x tccd"))
        XCTAssertTrue(step.command.contains("[ -z \"$pids\" ] || kill $pids"))
    }

    /// A fresh account has no per-user TCC.db, so those inserts are
    /// conditional; the system rows are not.
    func testTCCCaptureGuardsUserDBInsertsWithItsExistence() {
        let step = GuestProvisioningSteps.tccCapture(guestUsername: "agent")
        let userDB = "/Users/agent/Library/Application Support/com.apple.TCC/TCC.db"
        XCTAssertTrue(step.command.contains(" && { if [ -f \"\(userDB)\" ]; then "))
        XCTAssertTrue(step.command.contains("; fi; }"))
    }

    /// Every insert must sit inside the `&&` chain with grouped compound
    /// tails, so an insert failure propagates instead of being masked by a
    /// trailing `;` segment's success (measured live against a SIP-on guest:
    /// the step once reported success while every insert had failed).
    func testTCCCaptureCommandFailurePropagatesThroughTheChain() {
        let step = GuestProvisioningSteps.tccCapture(guestUsername: "agent")
        XCTAssertTrue(step.command.contains("INTEGER))\" && { if [ -f "),
                      "the last system insert must chain into the user-db guard group")
        XCTAssertTrue(step.command.contains("; fi; } && { pids=\"$(/usr/bin/pgrep -x tccd)\""),
                      "the user-db group must chain into the tccd restart group")
        XCTAssertTrue(step.command.hasSuffix("[ -z \"$pids\" ] || kill $pids; }"))
        XCTAssertFalse(step.command.contains("\" ; /usr/bin/sqlite3"),
                       "no insert may be severed from the chain by a semicolon")
        XCTAssertEqual(step.command.components(separatedBy: "/usr/bin/sqlite3 \"").count - 1, 10,
                      "4 system inserts plus 6 user-db inserts")
    }

    func testTCCCaptureCheckCountsScreenRecordingRowsElevated() {
        let step = GuestProvisioningSteps.tccCapture(guestUsername: "agent")
        XCTAssertTrue(step.check.contains("SELECT count(*) FROM access"))
        XCTAssertTrue(step.check.contains("service='kTCCServiceScreenCapture'"))
        XCTAssertTrue(step.check.contains("client IN ('com.apple.sshd-session',"
                                           + "'/usr/libexec/sshd-keygen-wrapper')"))
        XCTAssertTrue(step.check.contains("grep -qv \"^0$\""))
        XCTAssertTrue(step.failureHint.contains("csrutil disable"))
        XCTAssertTrue(step.failureHint.contains("debug_recovery_boot"))
    }

    /// The user TCC.db does not exist on a fresh account, so the automation
    /// step must create it (as the guest account, so tccd owns the file)
    /// before its inserts; the conditional inserts in tcc-capture measured
    /// live as silently skipped against the missing db.
    func testTCCAutomationCreatesTheUserDBeforeInsertingAppleEvents() {
        let step = GuestProvisioningSteps.tccAutomation(guestUsername: "agent")
        XCTAssertTrue(step.requiresElevation)
        let userDir = "/Users/agent/Library/Application Support/com.apple.TCC"
        XCTAssertTrue(step.command.contains(
            "sudo -u agent mkdir -p \"\(userDir)\""))
        XCTAssertTrue(step.command.contains(
            "sudo -u agent /usr/bin/sqlite3 \"\(userDir)/TCC.db\""))
        XCTAssertTrue(step.command.contains("CREATE TABLE IF NOT EXISTS access ("))
        XCTAssertTrue(step.command.contains("CREATE INDEX IF NOT EXISTS active_policy_id"))
        XCTAssertTrue(step.command.contains(
            "ON active_policy(policy_id); INSERT OR REPLACE INTO access ("),
                      "the schema's last statement must be semicolon-terminated before the "
                          + "inserts join it (measured live: sqlite3 rejects the run-on statement)")
    }

    func testTCCAutomationBakesAppleEventsAndAccessibilityForSSHIdentities() {
        let step = GuestProvisioningSteps.tccAutomation(guestUsername: "agent")
        let systemDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        for client in ["com.apple.sshd-session", "/usr/libexec/sshd-keygen-wrapper"] {
            XCTAssertTrue(step.command.contains(
                "'kTCCServiceAppleEvents', '\(client)'"))
            XCTAssertTrue(step.command.contains(
                "'kTCCServiceAccessibility', '\(client)'"))
        }
        XCTAssertTrue(step.command.contains("'com.apple.systemevents'"))
        XCTAssertTrue(step.command.contains("/usr/bin/sqlite3 \"\(systemDB)\""))
        XCTAssertFalse(step.command.contains("tccutil"),
                      "tccutil reset wipes the system-db rows tcc-capture baked")
    }

    func testTCCAutomationCommandFailurePropagatesThroughTheChain() {
        let step = GuestProvisioningSteps.tccAutomation(guestUsername: "agent")
        XCTAssertTrue(step.command.hasSuffix("[ -z \"$pids\" ] || kill $pids; }"))
        XCTAssertEqual(step.command.components(separatedBy: "/usr/bin/sqlite3 \"").count - 1,
                      3, "1 user-db schema+insert invocation plus 2 system-db inserts")
    }

    func testTCCAutomationCheckCountsBothDatabases() {
        let step = GuestProvisioningSteps.tccAutomation(guestUsername: "agent")
        XCTAssertTrue(step.check.contains("service='kTCCServiceAccessibility'"))
        XCTAssertTrue(step.check.contains(
            "service='kTCCServiceAppleEvents'"))
        XCTAssertTrue(step.check.contains(
            "indirect_object_identifier='com.apple.systemevents'"))
        XCTAssertTrue(step.check.contains("grep -qv \"^0$\""))
        XCTAssertTrue(step.failureHint.contains("csrutil disable"))
        XCTAssertTrue(step.failureHint.contains("debug_recovery_boot"))
    }

    func testAutomationModeStepRunsElevatedAndProbesTheStatusOutput() {
        let step = GuestProvisioningSteps.automationMode()
        XCTAssertTrue(step.requiresElevation)
        XCTAssertEqual(step.command,
                       "/usr/bin/automationmodetool "
                           + "enable-automationmode-without-authentication < /dev/null")
        XCTAssertEqual(step.check,
                       "/usr/bin/automationmodetool | /usr/bin/grep -q \"DOES NOT REQUIRE\"")
        XCTAssertTrue(step.failureHint.contains("GUI session"))
        XCTAssertTrue(step.failureHint.contains("27.3"))
    }

    func testScreenSharingStepGrantsPerUserAccessWithLegacyVNCOff() {
        let step = GuestProvisioningSteps.screenSharing(guestUsername: "agent")
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.contains("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart"))
        XCTAssertTrue(step.command.contains("-configure -clientopts -setvnclegacy -vnclegacy no"))
        XCTAssertTrue(step.command.contains("-activate -configure -allowAccessFor -specifiedUsers -access -on -users agent -privs -all -restart -agent"))
        XCTAssertFalse(step.command.contains("-vncpw"))
        XCTAssertFalse(step.command.contains("-allowAccessFor -allUsers"))
        XCTAssertTrue(step.check.contains("launchctl print system/com.apple.screensharing"))
        XCTAssertTrue(step.check.contains("ARD_AllLocalUsers"))
        XCTAssertTrue(step.check.contains("= \"0\" ]"))
    }

    func testSessionHygieneKeepsConsoleUnlockedAndAwake() {
        let step = GuestProvisioningSteps.sessionHygiene(guestUsername: "agent")
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.contains("sudo -u agent defaults -currentHost write com.apple.screensaver idleTime -int 0"))
        XCTAssertTrue(step.command.contains("sudo -u agent defaults write com.apple.screensaver askForPassword -int 0"))
        XCTAssertTrue(step.command.contains("pmset -a displaysleep 0 sleep 0 disksleep 0"))
        XCTAssertTrue(step.check.contains("sudo -u agent defaults -currentHost read com.apple.screensaver idleTime"))
        XCTAssertTrue(step.check.contains("pmset -g | grep -q \"displaysleep[[:space:]]*0\""))
    }

    func testFailureHintsMatchPerStep() {
        for step in steps() {
            XCTAssertEqual(step.failureHint, GuestProvisioningSteps.hint(for: step.id))
        }
        XCTAssertTrue(GuestProvisioningSteps.hint(for: "nonsense").contains("unknown step"))
    }
}
