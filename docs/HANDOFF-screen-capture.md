# Handoff — Screen capture (Tier 2) status on macOS 27 guests

Date: 2026-12-04. Branch `feat/permissions-system`, commits through `39e6133`.
This supplements `docs/PERMISSIONS-DESIGN.md`; the follow-up work below is
what remains.

## Bottom line

Tier 1 (SSH) is **done and proven hands-off inside the App Sandbox**,
including a root-cause fix for password delivery. The Tier 2 capture path is
fully implemented and unit-tested, its RFB client is **byte-perfect** (independ
ently verified), and it is blocked by macOS 27.2 itself: the guest's
screensharing daemon no longer accepts legacy VNC password authentication
from *any* client. That auth pivot is the remaining work.

## What works (verified end to end today)

### SSH first contact, sandboxed, zero interaction

- The old expect/pty password driver is deleted. Authentication is a
  two-attempt ladder: key-only BatchMode (no prompts, no burned rounds),
  then the managed password through OpenSSH's askpass mechanism
  (`SSH_ASKPASS_REQUIRE=force`, plus `PubkeyAuthentication=no` so the
  uninstalled key never wastes a round). Commit `bd3b9ba`.
- Root cause of the historical "askpass script: permission denied": proven
  from inside the running sandboxed app — `posix_spawn` of the
  **container-written** askpass script returns **EPERM** even with mode 0700
  and a byte-verified clean `#!/bin/sh` shebang, while `/bin/sh` reads that
  same script fine. No app-written script can ever be `SSH_ASKPASS`.
- The fix follows Apple's "Embedding a command-line tool in a sandboxed
  app": a tiny compiled **`VMCPAskpass`** target — entitlements exactly
  `app-sandbox` + `inherit`, `SKIP_INSTALL=YES`,
  `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`, identifier-matched signing —
  embedded into `Contents/MacOS` with code-sign-on-copy.
  `SSHKeyStore.ensureKeyMaterial` prefers the bundled helper; the generated
  container script remains only as the unsandboxed/test fallback.
  Verified at syscall level from the running app:
  `posix_spawn(bundled helper) = 0`, exit 0. Commit `2a6de22`.
- End-to-end from a running VM: `start_vm` → provisioning converges **all
  four steps** (ssh-key, sudo-drop-in, screen-sharing, session-hygiene)
  with no host windows, no host input events, no TCC prompts; subsequent
  `ssh_run` calls ride clean key auth (exit 0, no auth noise).

JSON-project wiring notes (the new `.xcproj` format): the dependency and
build settings went through the sanctioned `xcrun xcodeproj` CLI
(`target add-dependency`, `setting set`); the embed phase itself was added
to `project.xcproj` directly — a `copy` build phase with
`"bundle-base-path": "executables-directory"` on the app target, plus a
`target-membership` entry on the `<PRODUCTS>/VMCPAskpass` reference carrying
the phase name-path (`"VirtualizationMCP/copy/Embed Helper Tools"`) and
`"code-sign-on-copy": true`. Schema per the open-source
`apple/xcode-project-format`.

## The obstacle: macOS 27.2 rejects legacy VNC auth

Every link was verified individually, so the conclusion is firm:

1. **Client math is byte-perfect.** A live capture logged
   `challenge=98ee5a4e… response=a6bb18e9…`; recomputing the response
   independently (hand-derived bit-reversed key `A6769AF61A9ACA12`,
   CommonCrypto DES-ECB) reproduced it exactly.
2. **Password stores are correct.** kickstart on 27.2 still *writes*
   `/Library/Preferences/com.apple.VNCSettings.txt` correctly — its own
   output for our password is byte-identical to the documented XOR
   algorithm (`23 + 29·i` key schedule), which also reproduces the published
   "pass" → `6755221D8BA8C5E2FF1C39567390ADCA` vector. The System Settings
   GUI writes the same password as `VNCPassword` (base64 of the
   bit-reversed bytes) into `com.apple.RemoteManagement.plist` — the
   modern store. Both stores were set simultaneously, both service
   configurations tested (kickstart's Remote Management and the GUI's
   Screen Sharing — they are mutually exclusive services), and the daemon
   was `launchctl kickstart -k`'d after every change.
3. **All four DES derivations rejected** (commit `39e6133`): the capture
   climbs a ladder — spec bit-reversed encrypt, raw-key encrypt, and both
   decrypt forms — one fresh connection each, logging each rejection with
   the variant name. The 27.2 daemon refused all four, with growing
   inter-attempt delays (anti-brute-force behavior).
4. **Corroboration:** the host's own Screen Sharing.app connecting to the
   guest goes straight to account authentication (Apple's DH flow, RFB
   types 30/35) and never presents a VNC-password prompt; community reports
   describe third-party VNC clients failing against macOS 26.6+ ("protocol
   error … key length too large"), and Apple has deprecated kickstart's
   management of these services for years (view-only since 10.14, unable to
   enable Screen Sharing since 12.1).

Conclusion: legacy VNC password auth (RFB type 2) is dead on macOS 27.2.
No change on our side can revive the server side. The ladder stays: its
first (spec) step still serves any older guest where type 2 works, with
zero extra connections.

## Current state of the `screenshot` tool

- Surface: `screenshot` MCP tool (state_id required, optional host/
  timeout) → running-state check → `GuestProvisioningSteps.legacyVNCPassword`
  (first 8 chars of the managed password) →
  `VNCScreencaptureService.capturePNG` → PNG image content.
- Implementation: full RFB handshake, the DES ladder, framebuffer read
  (raw encoding), RGBA conversion, PNG encode — all unit-tested
  (152/152 green).
- Behavior on a 27.2 guest: deterministic "rejected the managed VNC
  password" after the ladder exhausts (each rejection logged with variant
  name, challenge, and response hex via NSLog).
- Independent known gap: the tool resolves the guest address from the DHCP
  lease file, which the sandbox cannot read. Pass `host=` (as all of
  today's testing did); the SSH NAT-probe fallback should be ported into
  this path.

## Follow-up options (rough order of promise)

1. **Apple DH authentication (RFB security types 30/35).** The
   account-based flow macOS's own clients use; it authenticates as
   `agent` with the managed password — both already provisioned
   hands-off. TigerVNC ≥ 1.14.1 implements it in the open ("Apple Mac
   auth"); that source is the reference for a host-side implementation.
   Substantial crypto work; the natural Tier 2 replacement on 27.x.
2. **Port the NAT-probe address fallback** into the capture path (small,
   independent of the auth pivot).
3. **Update the screen-sharing provisioning step** once the capture
   channel lands: the GUI's working configuration (Screen Sharing service
   on, Remote Management off, plist `VNCPassword`) differs from what
   kickstart configures; today it took manual GUI steps to reach that
   state.
4. **Channels evaluated and rejected:** VZ has no public framebuffer or
   pixel API for macOS guests (the display is `VZVirtualMachineView`
   only); in-guest `screencapture`/ScreenCaptureKit need Screen Recording
   TCC — the exact thing Tier 2 exists to avoid; the "request permission"
   flow requires someone to click a console prompt.

## Session addenda

- The guest's `vmex` virtiofs share still does not automount on macOS
  guests; the manual `mount_virtiofs` workaround from earlier sessions
  still applies.
- Relaunch discipline (now in `AGENTS.md`): the app's quit guard blocks
  quit while a VM runs, so relaunching with a live VM silently leaves two
  instances (the old one keeps the VM and port 7717). Always `stop_vm`
  over MCP first, then `xcode_StopProject`, then RunProject.
- Test-suite state: 152 tests green, covering the askpass ladder, the
  bundled-helper preference (with a pure seam for the bundle lookup),
  and the four DES variants (distinctness + decrypt round-trip).
- Commit trail: `bd3b9ba` (expect → askpass), `2a6de22` (embedded helper),
  `39e6133` (DES ladder + auth wire logging), plus this document.
