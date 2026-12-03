import XCTest

/// The pure shell builders for the post-setup steps: exact command and
/// probe strings, elevation requirements, and ordering.
@MainActor
final class GuestProvisioningStepsTests: XCTestCase {
    private func steps(publicKey: String = "ssh-ed25519 AAAA KEYBODY VirtualizationMCP",
                       guestUsername: String = "agent",
                       vncPassword: String = "hunter2ab") -> [GuestProvisioningStep] {
        GuestProvisioningSteps.all(publicKey: publicKey,
                                   guestUsername: guestUsername,
                                   vncPassword: vncPassword)
    }

    func testAllReturnsStepsInDependencyOrder() {
        XCTAssertEqual(steps().map { $0.id }, GuestProvisioningSteps.allIDs)
        XCTAssertEqual(GuestProvisioningSteps.allIDs.first, "ssh-key")
        XCTAssertEqual(GuestProvisioningSteps.allIDs.last, "session-hygiene")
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

    func testScreenSharingStepEnablesLegacyVNCWithPassword() {
        let step = GuestProvisioningSteps.screenSharing(vncPassword: "hunter2ab")
        XCTAssertTrue(step.requiresElevation)
        XCTAssertTrue(step.command.contains("/System/Library/CoreServices/RemoteManagement/ARDAgent.app/Contents/Resources/kickstart"))
        XCTAssertTrue(step.command.contains("-activate -configure -allowAccessFor -allUsers -privs -all"))
        XCTAssertTrue(step.command.contains("-setvnclegacy -vnclegacy yes"))
        XCTAssertTrue(step.command.contains("-setvncpw -vncpw hunter2ab"))
        XCTAssertEqual(step.check,
                       "launchctl print system/com.apple.screensharing >/dev/null 2>&1")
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
