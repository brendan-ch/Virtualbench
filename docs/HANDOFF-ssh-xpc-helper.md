# Handoff — Unsandboxed SSH helper (XPC service) for VirtualizationMCP

## Mission

Make the documented SSH flow (`ssh_run` / `ssh_info`) work inside the **App
Sandbox–enabled Release build** of VirtualizationMCP by moving process
execution (ssh, ssh-keyscan, lease-file read, askpass) into an embedded
**helper XPC service that runs without the App Sandbox**. The main app stays
sandboxed for distribution; the helper does the privileged-by-OS-config work.

Everything needed to reach parity with the currently-working *unsandboxed*
build is already implemented and committed on `main`; the helper is the last
piece. Do not redesign the SSH logic — reuse it.

## Current state of `main` (all verified, 65/65 tests passing)

| Commit | What it does |
|---|---|
| `8b69054` | Excludes two `#Preview` bodies from Release (`#if DEBUG`) so archives build |
| `dcb95c5` | Guest path mapping: Exchange share lives at `/Volumes/vmex/Exchange/...`; constants `VMConfigurationBuilder.exchangeShareTag` / `.exchangeShareName` |
| `10ffff3` | Lease-free guest IP resolution: probe `192.168.64.2–254:22` (NWConnection, batches of 64, 0.4 s timeout) + attribute candidate by matching its `ssh-keyscan` host-key blob against the managed `known_hosts`; lone reachable candidate wins. Entry point `GuestSSH.resolveGuestAddress(for:keys:)` |
| `5ef962f` | Password auth via an `/usr/bin/expect` driver (`GuestSSH.executeWithPassword`) — needed because the sandbox blocks `exec` of the askpass script |
| `68b38bf` | Strips `SSH_ASKPASS*` from the child environment so the pty prompt reaches expect |
| `1d4be8c` | Passes the managed password to the first SSH attempt (verified end to end on the unsandboxed build); expect driver now tolerates a missing `VMCP_PASSWORD` and propagates the real exit status (`lindex $result 3`) |
| `fdccbba` | `attachProject` creates **relative** symlinks for uploaded projects — virtiofs presents symlinks raw to the guest, so absolute host paths are broken links; uploads now resolve in the guest |

Key files:

- `VirtualizationMCP/Core/GuestSSH.swift` — all SSH execution: lease parsing
  (`leaseIPAddress(forMAC:leasesText:)`), NAT probe (`reachableSSHHosts`,
  `probeGuestAddress`), argv building (`buildArguments`), expect driver
  (`passwordExpectScript` / `passwordCommandScript` / `executeWithPassword`),
  process runner (`execute(arguments:environment:timeout:)`).
- `VirtualizationMCP/Core/SSHKeyStore.swift` — managed ed25519 keypair under
  `<base>/SSH`, `known_hosts` file, askpass script materialization.
- `VirtualizationMCP/Core/GuestCredentials.swift` — managed guest password
  (`<base>/Guest/password`, 28 alphanumeric chars).
- `VirtualizationMCP/MCP/MCPService.swift` — `ssh_run` / `ssh_info` MCP tools;
  `runSSHRun` builds key material and calls `GuestSSH.runElevatedCommand`.
- `VirtualizationMCP/Core/VMController.swift` — boot passes
  `VZMacGuestProvisioningOptions` (user `agent`, managed password, Remote
  Login, auto-login) on every start; Apple applies it at first boot only.
- Tests: `VirtualizationMCPTests/GuestSSHTests.swift`,
  `GuestSSHProbeTests.swift`, `GuestSSHLeaseTests.swift` (pure-logic tests;
  no network in the suite).

## The problem being solved (evidence)

With `ENABLE_APP_SANDBOX = YES` (target build setting), a sandboxed Release
build cannot authenticate over SSH, for two independently verified reasons:

1. **No controlling terminal for children.** `ssh -vvv` under the sandbox
   shows `read_passphrase: can't open /dev/tty: Device not configured`; ssh
   then submits *empty* passwords and the server disconnects with "Too many
   authentication failures". Probes with `expect` and even `/usr/bin/script`
   both yield "not a tty" for spawned children inside the sandbox.
2. **No exec of container scripts.** `ssh_askpass: exec(...askpass.sh):
   Operation not permitted` — the App Sandbox denies exec of the askpass
   helper in the app container.

The temporary-exception entitlement for `/var/db/dhcpd_leases`
(`com.apple.security.temporary-exception.files.absolute-path.read-only`) is
NOT honored under an Apple Development signing identity (verified empirically).
Apple's `VZMacGuestProvisioningOptions` has no SSH-key field, so VZ cannot
install the managed key natively either.

The unsandboxed build (archive with `ENABLE_APP_SANDBOX=NO`, export with
`xcodebuild -exportArchive`, options plist checked in at
`build/unsandboxed-export/exportOptions.plist`) works end to end: lease read,
key/password auth, subnet probe. That is the reference behavior.

## Design guidance for the helper

- New **XPC Service target** embedded in the app (`embedInAppNamed`).
  The Xcode MCP tool `XcodeNewTarget` with an appropriate XPC service
  template works; the project uses the **new JSON project format**
  (`project.xcproj`) — never hand-edit, and note these traps from AGENTS.md:
  target-level `build-settings` do NOT inherit project-level ones, so the
  helper target must redeclare `SWIFT_VERSION`, `SDKROOT`, deployment target;
  `dependencies` reference target *names*.
- The helper target must have `ENABLE_APP_SANDBOX = NO` (or simply not set it
  — the app's value does not propagate). No sandbox entitlement in its
  entitlements file. It inherits the app's code signing.
- Keep the helper **minimal and generic**: two or three RPCs, e.g.
  - `readLeaseFile() -> String` (or `readFileAtFixedPath` restricted to
    `/var/db/dhcpd_leases`),
  - `runProcess(argv: [String], environment: [String: String],
    timeout: TimeInterval) -> {exitCode, stdout, stderr, timedOut}`
  This single generic call covers ssh, ssh-keyscan and the expect driver; the
  askpass mechanism then works again as originally designed (it only ever
  failed because of the sandbox), so the expect path can stay as-is and will
  simply never be needed — or you can keep `GuestSSH` choosing the plain
  askpass path when the helper reports it is unsandboxed. Simplest correct
  approach: route ALL of `GuestSSH.execute` through the helper and leave the
  rest of the file untouched.
- Wire-up point: `GuestSSH.execute(arguments:environment:timeout:)` is the
  single choke point for process execution (used by `runCommand`, the probe's
  `scannedHostKeyBlobs`, and `executeWithPassword`). Replace its body with an
  XPC round-trip to the helper; fall back to direct execution if the helper
  is unavailable (Debug/preview contexts and the test target have no helper —
  tests call `execute` directly and must keep passing).
- `GuestSSH.leaseIPAddress(for:)` reads `/var/db/dhcpd_leases` directly —
  route that file read through the helper as well (it is the only reason the
  lease path fails under the sandbox).
- macOS on-demand XPC: use `NSXPCConnection` with the service name from
  `CFBundleServiceName` in the helper's Info.plist; connect lazily per call
  (commands are long-running — set
  `remoteObjectProxy` with ` interruptionHandler`, and keep a 900 s ceiling
  matching `GuestSSH.maximumTimeoutSeconds`).
- Conventions: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` — mark helper
  service classes appropriately; imports are not re-exported
  (`SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY`), so import what you use
  (e.g. `import Combine` next to `@Published`).
- Hygiene rules: no comments unless they explain intent that code cannot;
  minimal diffs; never weaken a test; commit after every verified iteration.

## Acceptance criteria (DONE WHEN)

- [ ] `xcodebuild build` Debug succeeds; test suite passes via
      `xcodebuild build -project VirtualizationMCP.xcodeproj -target
      VirtualizationMCPTests -configuration Debug -sdk macosx -quiet` then
      `xcrun xctest build/Debug/VirtualizationMCPTests.xctest`
      (73 tests today; add pure-logic tests for any new parsing/wiring).
- [ ] A **sandboxed Release archive** builds
      (`xcodebuild archive -scheme VirtualizationMCP -configuration Release
      -destination "generic/platform=macOS"`, default signing, team
      `4A9XHUS87Q`) and exports (options plist as above).
- [ ] With only that sandboxed build running (port 7717), over the MCP:
      `start_vm` on state `A6159431-C3A2-4288-986B-1154FD02D569`, then
      `ssh_run` with no `host` executes `echo ok && ipconfig getifaddr en0`
      in the guest (guest IP resolves via lease file or NAT probe), and
      `ssh_run` with `elevated=true` runs a root command successfully.
- [ ] The XPC helper never widens host access beyond: reading
      `/var/db/dhcpd_leases` and spawning the process argv it is given by the
      app (the app is the only client; the helper is embedded in the bundle
      and launched on demand).
- [ ] `git commit` after each verified step.

## Known unrelated issues (do not fix here, note them)

- The Exchange virtiofs share does not automount on macOS 27.2 guests with a
  custom tag; Apple's `VZVirtioFileSystemDeviceConfiguration
  .macOSGuestAutomountTag` is the documented automount hook (would change the
  guest-visible path — coordinate with `exchangeShareTag`). Until then, mount
  manually in the guest: `sudo mkdir -p /Volumes/vmex && sudo mount_virtiofs
  vmex /Volumes/vmex`.
- Guest authorized_keys was never installed (no code installs it); key auth
  therefore falls back to the managed password. If you want key auth to
  actually work, the follow-up is a guest-side first-boot key install
  (image-level bootstrap), documented as the long-term plan in the docs gap
  analysis from 2026-12-02.
- Cosmetic: in password mode, ssh output through expect includes the
  `spawn /bin/sh ...` line and the password prompt echo in stdout.
