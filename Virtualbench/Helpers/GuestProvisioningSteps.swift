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
/// every elevated step relies on, then the Exchange mount (transient — a
/// macOS guest does not auto-mount the virtiofs share, so the probe
/// re-evaluates the live mount state on every start), then the TCC bake
/// that lets an SSH session run `screencapture` in the guest (needs SIP
/// off in the state), the Screen Sharing enable Apple's own viewer
/// connects through, and the session hygiene that keeps the
/// auto-logged-in console from ever locking.
enum GuestProvisioningSteps {
    static let flavorVersion = 5

    static let allIDs = ["ssh-key", "sudo-drop-in", "mount-exchange", "tcc-capture",
                         "tcc-automation", "automation-mode", "screen-sharing",
                         "session-hygiene"]

    /// Human-readable guidance appended to a failed step's status entry.
    static func hint(for stepID: String) -> String {
        switch stepID {
        case "ssh-key":
            return "the managed SSH public key could not be installed for the guest account"
        case "sudo-drop-in":
            return "passwordless sudo could not be installed in the guest"
        case "mount-exchange":
            return "the guest could not mount the Exchange share; the virtiofs "
                + "device must be present in the state and /Volumes/vmex must "
                + "be mountable — re-run on the next normal start (a recovery "
                + "boot skips provisioning)"
        case "tcc-capture":
            return "the Screen Recording grant for SSH captures could not be baked; "
                + "SIP must be disabled in this state — boot into Recovery with "
                + "debug_recovery_boot, run csrutil disable in the recovery Terminal "
                + "with the managed credentials, and reboot the guest"
        case "tcc-automation":
            return "the Apple Events and Accessibility grants for SSH UI scripting "
                + "could not be baked; SIP must be disabled in this state — boot into "
                + "Recovery with debug_recovery_boot, run csrutil disable in the "
                + "recovery Terminal with the managed credentials, and reboot the guest"
        case "automation-mode":
            return "the device could not be marked as not requiring user "
                + "authentication to enable Automation Mode; on macOS 27.3+ "
                + "the tool always prompts in the UI instead of accepting a "
                + "password from the shell — approve it once from a GUI "
                + "session (e.g. over Screen Sharing) with the managed "
                + "credentials"
        case "screen-sharing":
            return "the guest's Screen Sharing could not be enabled for remote viewing"
        case "session-hygiene":
            return "the guest console could not be kept unlocked and always-on"
        case "grow-boot-disk":
            return "the boot disk's grown space could not be attached to the APFS "
                + "container; the guest's partition map must be editable (SIP off — "
                + "see debug_recovery_boot) and the installer's trailing "
                + "Apple_APFS_Recovery partition is erased in the process (recovery "
                + "boots keep working without it — verified live). Growing a state "
                + "before its first boot avoids the operation entirely"
        default:
            return "unknown step \(stepID)"
        }
    }

    static func all(state: VMStateEntity,
                    publicKey: String,
                     guestUsername: String) -> [GuestProvisioningStep] {
        var steps = [sshKey(publicKey: publicKey),
                     sudoDropIn(guestUsername: guestUsername),
                     mountExchange(),
                     tccCapture(guestUsername: guestUsername),
                     tccAutomation(guestUsername: guestUsername),
                     automationMode(),
                     screenSharing(guestUsername: guestUsername),
                     sessionHygiene(guestUsername: guestUsername)]
        // The grown-space completion only exists for states that requested a
        // base-storage resize; for everything else the step is absent so no
        // partition surgery is ever run unprompted.
        if state.baseStorageSizeBytes != nil {
            steps.append(growBootDisk())
        }
        return steps
    }

    /// The step IDs a given state runs: the base flavor plus the grow step
    /// for states that requested a base-storage resize (see `all`).
    static func ids(for state: VMStateEntity) -> [String] {
        var ids = allIDs
        if state.baseStorageSizeBytes != nil { ids.append("grow-boot-disk") }
        return ids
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

    /// Mounts the Exchange share at /Volumes/vmex so the guest sees the
    /// attached projects at /Volumes/vmex/Exchange/Projects/<name> without
    /// a manual `mount_virtiofs`. Unlike the baked steps its effect is
    /// transient — a macOS guest never auto-mounts the virtiofs share and
    /// a mount does not survive a reboot — so the check probes the live
    /// mount state and the probe pass re-evaluates it on every start; the
    /// command short-circuits when the share is already visible. Runs
    /// under passwordless sudo like the other elevated steps (mounting
    /// requires root).
    static func mountExchange() -> GuestProvisioningStep {
        GuestProvisioningStep(
            id: "mount-exchange",
            requiresElevation: true,
            command: "[ -d /Volumes/vmex/Exchange ] || "
                + "{ mkdir -p /Volumes/vmex && /sbin/mount_virtiofs vmex /Volumes/vmex; }",
            check: "test -d /Volumes/vmex/Exchange",
            failureHint: hint(for: "mount-exchange"))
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

    /// Bakes the grants an SSH session needs to drive the guest's UI with
    /// AppleScript: Apple Events → System Events (per-user TCC.db) plus
    /// Accessibility (system TCC.db) for the identities macOS attributes
    /// sshd-launched processes to. A fresh account has no per-user TCC.db
    /// — the same gap that once swallowed the tcc-capture user rows — so
    /// this step creates that db first, running as the guest account so
    /// tccd owns it. `tccutil reset` must not be used for this: measured
    /// live, it wipes the system-db ScreenCapture rows tcc-capture baked.
    /// Like tcc-capture it needs SIP off, and its schema matches the
    /// macOS 26+ tables verbatim.
    static func tccAutomation(guestUsername: String) -> GuestProvisioningStep {
        let systemDB = "/Library/Application Support/com.apple.TCC/TCC.db"
        let userDir = "/Users/\(guestUsername)/Library/Application Support/com.apple.TCC"
        let userDB = "\(userDir)/TCC.db"
        let identities: [(client: String, clientType: Int)] = [
            ("com.apple.sshd-session", 0),
            ("/usr/libexec/sshd-keygen-wrapper", 1),
        ]
        let appleEvents = identities.map {
            tccInsertSQL(service: "kTCCServiceAppleEvents",
                         client: $0.client, clientType: $0.clientType,
                         indirectObjectIdentifier: "com.apple.systemevents")
        }
        let accessibility = identities.map {
            tccInsertSQL(service: "kTCCServiceAccessibility",
                         client: $0.client, clientType: $0.clientType)
        }
        let userSQL = userDBSchema + "; " + appleEvents.joined(separator: "; ")
        let userPart = "sudo -u \(guestUsername) mkdir -p \"\(userDir)\" && "
            + "sudo -u \(guestUsername) /usr/bin/sqlite3 \"\(userDB)\" \"\(userSQL)\""
        let systemPart = accessibility
            .map { "/usr/bin/sqlite3 \"\(systemDB)\" \"\($0)\"" }
            .joined(separator: " && ")
        let restartTCCd = "pids=\"$(/usr/bin/pgrep -x tccd)\"; "
            + "[ -z \"$pids\" ] || kill $pids"
        let checkSystem = "SELECT count(*) FROM access WHERE "
            + "service='kTCCServiceAccessibility' AND client IN "
            + "('com.apple.sshd-session','/usr/libexec/sshd-keygen-wrapper')"
        let checkUser = "SELECT count(*) FROM access WHERE "
            + "service='kTCCServiceAppleEvents' "
            + "AND indirect_object_identifier='com.apple.systemevents'"
        return GuestProvisioningStep(
            id: "tcc-automation",
            requiresElevation: true,
            command: userPart + " && " + systemPart + " && { " + restartTCCd + "; }",
            check: "/usr/bin/sqlite3 \"\(systemDB)\" \"\(checkSystem)\" "
                + "| /usr/bin/grep -qv \"^0$\" && "
                + "sudo -u \(guestUsername) /usr/bin/sqlite3 \"\(userDB)\" \"\(checkUser)\" "
                + "| /usr/bin/grep -qv \"^0$\"",
            failureHint: hint(for: "tcc-automation"))
    }

    /// The macOS 26+ per-user TCC schema, `IF NOT EXISTS` so the step is
    /// idempotent; captured verbatim from a live guest because tccd rejects
    /// a db missing the tables it expects.
    static let userDBSchema = "CREATE TABLE IF NOT EXISTS admin "
        + "(key TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL); "
        + "CREATE TABLE IF NOT EXISTS policies (id INTEGER NOT NULL PRIMARY KEY, "
        + "bundle_id TEXT NOT NULL, uuid TEXT NOT NULL, display TEXT NOT NULL, "
        + "UNIQUE (bundle_id, uuid)); "
        + "CREATE TABLE IF NOT EXISTS active_policy (client TEXT NOT NULL, "
        + "client_type INTEGER NOT NULL, policy_id INTEGER NOT NULL, "
        + "PRIMARY KEY (client, client_type), "
        + "FOREIGN KEY (policy_id) REFERENCES policies(id) ON DELETE CASCADE ON UPDATE CASCADE); "
        + "CREATE TABLE IF NOT EXISTS access (service TEXT NOT NULL, "
        + "client TEXT NOT NULL, client_type INTEGER NOT NULL, "
        + "auth_value INTEGER NOT NULL, auth_reason INTEGER NOT NULL, "
        + "auth_version INTEGER NOT NULL, csreq BLOB, policy_id INTEGER, "
        + "indirect_object_identifier_type INTEGER, "
        + "indirect_object_identifier TEXT NOT NULL DEFAULT 'UNUSED', "
        + "indirect_object_code_identity BLOB, flags INTEGER, "
        + "last_modified INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)), "
        + "pid INTEGER, pid_version INTEGER, "
        + "boot_uuid TEXT NOT NULL DEFAULT 'UNUSED', "
        + "last_reminded INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)), "
        + "one_time_reprompt_eligible INTEGER, "
        + "reminder_count INTEGER NOT NULL DEFAULT 0, "
        + "PRIMARY KEY (service, client, client_type, indirect_object_identifier), "
        + "FOREIGN KEY (policy_id) REFERENCES policies(id) ON DELETE CASCADE ON UPDATE CASCADE); "
        + "CREATE TABLE IF NOT EXISTS access_overrides (service TEXT NOT NULL PRIMARY KEY); "
        + "CREATE TABLE IF NOT EXISTS expired (service TEXT NOT NULL, "
        + "client TEXT NOT NULL, client_type INTEGER NOT NULL, csreq BLOB, "
        + "last_modified INTEGER NOT NULL, "
        + "expired_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)), "
        + "PRIMARY KEY (service, client, client_type)); "
        + "CREATE TABLE IF NOT EXISTS integrity_flag "
        + "(key TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL); "
        + "CREATE TABLE IF NOT EXISTS managed_overrides (service TEXT NOT NULL, "
        + "client TEXT NOT NULL, client_type INTEGER NOT NULL, "
        + "auth_value INTEGER NOT NULL DEFAULT 1, auth_reason INTEGER NOT NULL, "
        + "auth_version INTEGER NOT NULL, csreq BLOB, policy_id INTEGER, "
        + "indirect_object_identifier_type INTEGER, "
        + "indirect_object_identifier TEXT NOT NULL DEFAULT 'UNUSED', "
        + "indirect_object_code_identity BLOB, "
        + "flags INTEGER NOT NULL DEFAULT 0, "
        + "last_modified INTEGER NOT NULL DEFAULT (CAST(strftime('%s','now') AS INTEGER)), "
        + "one_time_reprompt_eligible INTEGER, admin_auth_value INTEGER NOT NULL, "
        + "PRIMARY KEY (service, client, client_type, indirect_object_identifier), "
        + "FOREIGN KEY (policy_id) REFERENCES policies(id) ON DELETE CASCADE ON UPDATE CASCADE); "
        + "CREATE INDEX IF NOT EXISTS active_policy_id ON active_policy(policy_id)"

    /// Removes the Authorization Services password gate that otherwise
    /// stalls unattended XCTest UI runs ("XCTest is trying to Enable UI
    /// Automation. Enter the password…"): `automationmodetool` marks the
    /// device as not requiring user authentication to enable Automation
    /// Mode, which XCTest then flips on by itself. TCC grants stay the
    /// tcc-automation step's job. The setting persists across reboots, so
    /// this is once per state. Runs under passwordless sudo like the
    /// CI-documented `sudo automationmodetool …`. The tool always prints
    /// a "Enter the password for user 'root'" prompt and reads stdin —
    /// on an SSH channel that read blocks forever, so the command points
    /// stdin at /dev/null; measured live, the tool then proceeds and
    /// succeeds without the password (the caller is already root). On
    /// macOS 27.3+ the tool stopped accepting shell passwords and needs
    /// a one-time GUI approval instead (see the hint).
    static func automationMode() -> GuestProvisioningStep {
        GuestProvisioningStep(
            id: "automation-mode",
            requiresElevation: true,
            command: "/usr/bin/automationmodetool "
                + "enable-automationmode-without-authentication < /dev/null",
            check: "/usr/bin/automationmodetool | /usr/bin/grep -q "
                + "\"DOES NOT REQUIRE\"",
            failureHint: hint(for: "automation-mode"))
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

    /// Completes a base-storage growth inside the guest. Growing the boot
    /// disk extends the device, but the installer leaves a trailing
    /// Apple_APFS_Recovery partition after the APFS container, so the free
    /// space is stranded: the container cannot grow across it (-69519). The
    /// command grows the partition map (`repairDisk`, Y-piped for its
    /// prompt), erases that recovery partition — verified live that VZ
    /// recovery boots keep working without it — and expands the container
    /// into the freed space. The probe detects a pending growth as a free
    /// span above 1 GiB (2,097,152 sectors) on the boot disk, so it is a
    /// cheap no-op for states whose container already fills the device.
    /// Command strings verified live on a macOS 27.2 guest with a 96 GiB
    /// pending growth.
    static func growBootDisk() -> GuestProvisioningStep {
        GuestProvisioningStep(
            id: "grow-boot-disk",
            requiresElevation: true,
            command: "printf Y | diskutil repairDisk disk0 && "
                + "{ diskutil info disk0s3 2>/dev/null | grep -q Apple_APFS_Recovery "
                + "&& diskutil eraseVolume free free disk0s3 || true; } && "
                + "diskutil apfs resizeContainer disk0s2 0",
            check: "gpt show disk0 | awk 'NF == 2 && $2 > 2097152 "
                + "{found=1} END {exit !found}'",
            failureHint: hint(for: "grow-boot-disk"))
    }
}
