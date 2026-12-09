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
/// every elevated step relies on, then the TCC bake that lets an SSH
/// session run `screencapture` in the guest (needs SIP off in the state),
/// the Screen Sharing enable Apple's own viewer connects through, and the
/// session hygiene that keeps the auto-logged-in console from ever
/// locking.
enum GuestProvisioningSteps {
    static let flavorVersion = 2

    static let allIDs = ["ssh-key", "sudo-drop-in", "tcc-capture", "screen-sharing",
                         "session-hygiene"]

    /// Human-readable guidance appended to a failed step's status entry.
    static func hint(for stepID: String) -> String {
        switch stepID {
        case "ssh-key":
            return "the managed SSH public key could not be installed for the guest account"
        case "sudo-drop-in":
            return "passwordless sudo could not be installed in the guest"
        case "tcc-capture":
            return "the Screen Recording grant for SSH captures could not be baked; "
                + "SIP must be disabled in this state — boot into Recovery with "
                + "debug_recovery_boot, run csrutil disable in the recovery Terminal "
                + "with the managed credentials, and reboot the guest"
        case "screen-sharing":
            return "the guest's Screen Sharing could not be enabled for remote viewing"
        case "session-hygiene":
            return "the guest console could not be kept unlocked and always-on"
        default:
            return "unknown step \(stepID)"
        }
    }

    static func all(publicKey: String,
                     guestUsername: String) -> [GuestProvisioningStep] {
        [sshKey(publicKey: publicKey),
         sudoDropIn(guestUsername: guestUsername),
         tccCapture(guestUsername: guestUsername),
         screenSharing(guestUsername: guestUsername),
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

    /// Bakes the TCC grants an SSH session needs to capture and drive the
    /// guest's screen: Screen Recording (`kTCCServiceScreenCapture`) for
    /// both attribution identities macOS uses for sshd (the session bundle
    /// and the keygen-wrapper path), plus PostEvent and AppleEvents →
    /// System Events for input driving. Requires SIP off in the state —
    /// with SIP on the system TCC.db is read-only even to root, so this
    /// step fails until recovery's `csrutil disable` has run (see the
    /// hint). The full-column INSERT shape matches the schema macOS 26+
    /// expects (csreq NULL for Apple platform binaries, boot_uuid UNUSED).
    static func tccCapture(guestUsername: String) -> GuestProvisioningStep {
        let systemDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let userDB = "/Users/\(guestUsername)/Library/Application Support/com.apple.TCC/TCC.db"
        let captureAndInput = [
            tccInsertSQL(service: "kTCCServiceScreenCapture",
                         client: "com.apple.sshd-session", clientType: 0),
            tccInsertSQL(service: "kTCCServiceScreenCapture",
                         client: "/usr/libexec/sshd-keygen-wrapper", clientType: 1),
            tccInsertSQL(service: "kTCCServicePostEvent",
                         client: "com.apple.sshd-session", clientType: 0),
            tccInsertSQL(service: "kTCCServicePostEvent",
                         client: "/usr/libexec/sshd-keygen-wrapper", clientType: 1),
        ]
        let appleEvents = [
            tccInsertSQL(service: "kTCCServiceAppleEvents",
                         client: "com.apple.sshd-session", clientType: 0,
                         indirectObjectIdentifier: "com.apple.systemevents"),
            tccInsertSQL(service: "kTCCServiceAppleEvents",
                         client: "/usr/libexec/sshd-keygen-wrapper", clientType: 1,
                         indirectObjectIdentifier: "com.apple.systemevents"),
        ]
        let run = { (db: String, sql: String) in
            "/usr/bin/sqlite3 \"\(db)\" \"\(sql)\""
        }
        let system = captureAndInput.map { run(systemDB, $0) }
        let userInserts = (captureAndInput + appleEvents).map { run(userDB, $0) }
            .joined(separator: " && ")
        // A fresh account has no per-user TCC.db until tccd creates one, so
        // the user-db rows are conditional; the system rows are not. The
        // `if` yields 0 when the db is absent, keeping the chain honest.
        let userPart = "{ if [ -f \"\(userDB)\" ]; then \(userInserts); fi; }"
        let restartTCCd = "pids=\"$(/usr/bin/pgrep -x tccd)\"; "
            + "[ -z \"$pids\" ] || kill $pids"
        let checkSQL = "SELECT count(*) FROM access WHERE "
            + "service='kTCCServiceScreenCapture' AND client IN "
            + "('com.apple.sshd-session','/usr/libexec/sshd-keygen-wrapper')"
        return GuestProvisioningStep(
            id: "tcc-capture",
            requiresElevation: true,
            command: (system + [userPart]).joined(separator: " && ")
                + " && { " + restartTCCd + "; }",
            check: "/usr/bin/sqlite3 \"\(systemDB)\" \"\(checkSQL)\" "
                + "| /usr/bin/grep -qv \"^0$\"",
            failureHint: hint(for: "tcc-capture"))
    }

    /// The full-column INSERT the macOS 26+ TCC schema expects; csreq is
    /// NULL for Apple platform binaries, whose identity TCC already knows.
    static func tccInsertSQL(service: String,
                             client: String,
                             clientType: Int,
                             indirectObjectIdentifier: String = "UNUSED") -> String {
        "INSERT OR REPLACE INTO access (service, client, client_type, "
            + "auth_value, auth_reason, auth_version, csreq, policy_id, "
            + "indirect_object_identifier_type, indirect_object_identifier, "
            + "indirect_object_code_identity, flags, last_modified, pid, "
            + "pid_version, boot_uuid, last_reminded) "
            + "VALUES ('\(service)', '\(client)', \(clientType), 2, 4, 1, "
            + "NULL, NULL, 0, '\(indirectObjectIdentifier)', NULL, 0, "
            + "CAST(strftime('%s','now') AS INTEGER), NULL, NULL, 'UNUSED', "
            + "CAST(strftime('%s','now') AS INTEGER))"
    }

    /// Turns on the guest's own Screen Sharing for the managed account only
    /// (ARD_AllLocalUsers=0, legacy VNC off), the mode Apple's Screen
    /// Sharing.app authenticates to; interactive control still works while
    /// the password-bearing legacy VNC toggle stays disabled.
    static func screenSharing(guestUsername: String) -> GuestProvisioningStep {
        let kickstart = "/System/Library/CoreServices/RemoteManagement/ARDAgent.app"
            + "/Contents/Resources/kickstart"
        return GuestProvisioningStep(
            id: "screen-sharing",
            requiresElevation: true,
            command: "\(kickstart) -configure -clientopts -setvnclegacy "
                + "-vnclegacy no; "
                + "\(kickstart) -activate -configure -allowAccessFor "
                + "-specifiedUsers -access -on -users \(guestUsername) "
                + "-privs -all -restart -agent",
            check: "launchctl print system/com.apple.screensharing >/dev/null 2>&1 "
                + "&& [ \"$(defaults read /Library/Preferences/"
                + "com.apple.RemoteManagement.plist ARD_AllLocalUsers "
                + "2>/dev/null)\" = \"0\" ]",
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
