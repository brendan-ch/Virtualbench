import Foundation

/// One idempotent post-setup step the app runs in a freshly provisioned
/// guest over SSH. `check` exits 0 when the step's effect already exists,
/// so revisiting a provisioned state costs one cheap probe per step;
/// `command` is safe to run repeatedly.
struct GuestProvisioningStep: Equatable {
    let id: String
    let requiresElevation: Bool
    let command: String
    let check: String
    let failureHint: String
}

/// The default post-setup flavor, in dependency order: the SSH key lands
/// first so later steps can authenticate with it, then the sudo drop-in
/// every elevated step relies on, then the Screen Sharing enable that
/// host-side capture connects through, and the session hygiene that keeps
/// the auto-logged-in console from ever locking.
enum GuestProvisioningSteps {
    static let flavorVersion = 1

    static let allIDs = ["ssh-key", "sudo-drop-in", "screen-sharing", "session-hygiene"]

    /// The legacy VNC password derived from the managed guest password: both
    /// the provisioning step that installs it and the host-side capture that
    /// authenticates with it use this one derivation.
    static func legacyVNCPassword(managedPassword: String) -> String {
        String(managedPassword.prefix(8))
    }

    /// Human-readable guidance appended to a failed step's status entry.
    static func hint(for stepID: String) -> String {
        switch stepID {
        case "ssh-key":
            return "the managed SSH public key could not be installed for the guest account"
        case "sudo-drop-in":
            return "passwordless sudo could not be installed in the guest"
        case "screen-sharing":
            return "the guest's Screen Sharing could not be enabled for host-side capture"
        case "session-hygiene":
            return "the guest console could not be kept unlocked and always-on"
        default:
            return "unknown step \(stepID)"
        }
    }

    static func all(publicKey: String,
                     guestUsername: String,
                     vncPassword: String) -> [GuestProvisioningStep] {
        [sshKey(publicKey: publicKey),
         sudoDropIn(guestUsername: guestUsername),
         screenSharing(vncPassword: vncPassword),
         sessionHygiene(guestUsername: guestUsername)]
    }

    /// Installs the app's public key into the guest agent account so every
    /// later connection runs on key auth. Runs unprivileged; the account's
    /// password answers the first connection.
    static func sshKey(publicKey: String) -> GuestProvisioningStep {
        let key = GuestSSH.shellQuote(publicKey)
        return GuestProvisioningStep(
            id: "ssh-key",
            requiresElevation: false,
            command: "mkdir -p ~/.ssh && chmod 700 ~/.ssh; "
                + "touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys; "
                + "grep -qF \(key) ~/.ssh/authorized_keys || echo \(key) >> ~/.ssh/authorized_keys",
            check: "test -f ~/.ssh/authorized_keys && grep -qF \(key) ~/.ssh/authorized_keys",
            failureHint: hint(for: "ssh-key"))
    }

    /// The passwordless sudoers drop-in; mirrors the self-install that
    /// `ssh_run` performs on first elevated use, so elevated MCP commands
    /// never need the managed password again.
    static func sudoDropIn(guestUsername: String) -> GuestProvisioningStep {
        GuestProvisioningStep(
            id: "sudo-drop-in",
            requiresElevation: true,
            command: "if [ ! -f /etc/sudoers.d/vmcp-agent ]; then "
                + "printf '%s\\n' '\(guestUsername) ALL=(ALL) NOPASSWD: ALL' "
                + "> /etc/sudoers.d/vmcp-agent; chmod 0440 /etc/sudoers.d/vmcp-agent; fi",
            check: "test -f /etc/sudoers.d/vmcp-agent",
            failureHint: hint(for: "sudo-drop-in"))
    }

    /// Turns on the guest's own Screen Sharing with legacy VNC access, the
    /// privileged system service that host-side capture reads frames from —
    /// no TCC grant exists to obtain because a system daemon does the work.
    static func screenSharing(vncPassword: String) -> GuestProvisioningStep {
        let kickstart = "/System/Library/CoreServices/RemoteManagement/ARDAgent.app"
            + "/Contents/Resources/kickstart"
        return GuestProvisioningStep(
            id: "screen-sharing",
            requiresElevation: true,
            command: "\(kickstart) -activate -configure -allowAccessFor -allUsers "
                + "-privs -all -clientopts -setvnclegacy -vnclegacy yes "
                + "-setvncpw -vncpw \(vncPassword)",
            check: "launchctl print system/com.apple.screensharing >/dev/null 2>&1",
            failureHint: hint(for: "screen-sharing"))
    }

    /// Keeps the auto-logged-in console usable forever: no screensaver, no
    /// password-on-wake, no display or system sleep. Without this, host-side
    /// capture eventually stares at a lock screen.
    static func sessionHygiene(guestUsername: String) -> GuestProvisioningStep {
        let asUser = "sudo -u \(guestUsername) "
        return GuestProvisioningStep(
            id: "session-hygiene",
            requiresElevation: true,
            command: asUser + "defaults -currentHost write com.apple.screensaver idleTime -int 0; "
                + asUser + "defaults write com.apple.screensaver askForPassword -int 0; "
                + "pmset -a displaysleep 0 sleep 0 disksleep 0",
            check: "[ \"$(sudo -u \(guestUsername) defaults -currentHost read "
                + "com.apple.screensaver idleTime 2>/dev/null)\" = \"0\" ] "
                + "&& pmset -g | grep -q \"displaysleep[[:space:]]*0\"",
            failureHint: hint(for: "session-hygiene"))
    }
}
