# Guest permissions & post-setup provisioning — design

Status: design, agreed 2026-12-03. The step system and the screenshot
rework are implemented on `feat/permissions-system` (unit-tested; see
Goal 3 in `docs/GOALS.md`); the remaining exit criteria need runtime
verification against a real macOS 27 guest. References updated to
the role-based source layout (`Services/`, `Stores/`, `Helpers/`,
`Entities/`). Decisions are marked **DECIDED**; everything else is context.

## Problem

A freshly installed state is SSH-reachable but not automation-ready:

- First-boot provisioning (VZ `VZMacGuestProvisioningOptions`) creates the
  agent account, auto-login, and Remote Login — but the app's SSH public key
  must still be installed by hand (`Stores/SSHKeyStore.swift` mirrors it into
  the Exchange share; nothing ever runs the install), and passwordless sudo
  materializes only lazily, inside the first elevated command's `sudo -S`
  wrapper.
- Anything GUI-side fails: `screencapture` over SSH returns a black frame
  (Screen Recording TCC), input synthesis and AppleScript UI scripting are
  blocked (Accessibility TCC), and in a background guest nobody can click the
  consent dialogs.
- The product constraint: VMs run entirely in the background. No host
  windows may be required, no host input events may be synthesized, and the
  host app itself must never need host-level permissions.

## Research findings

1. **The Virtualization framework has no permission API.**
   `VZMacGuestProvisioningOptions` covers exactly `fullName`, `username`,
   `password`, `logsInAutomatically`, `enablesRemoteLogin` — evaluated only on
   first boot. There is no TCC capability anywhere in the framework.
2. **There is no public headless display/input API.** `VZVirtualMachineView`
   is the only documented surface for both framebuffer rendering and key/point
   event delivery; `VZVirtualMachineViewAdaptor` is a Sendable wrapper, not a
   capture path. The framework's own VNC server (`_VZVNCServer`) is private
   API (tart exposes it only as `--vnc-experimental`, with crash reports).
3. **On stock guests (SIP on), TCC cannot be granted programmatically.**
   `tccutil` only resets. Direct `TCC.db` writes are blocked even from root.
   The tart/desktest ecosystem gets them by shipping **SIP-disabled base
   images** and writing grant rows (with `csreq` blobs) for the SSH session
   binaries — which drift across macOS versions (`sshd-keygen-wrapper` →
   `com.apple.sshd-session`).
4. **MDM paths are not fully silent on macOS 27.** PPPC requires MDM
   enrollment; Screen Recording / Full Disk Access remain PPPC-grantable, but
   **Accessibility via PPPC is deprecated in 26.2 and removed in 27.0** — the
   replacement (DDM `com.apple.configuration.app.settings` `Privacy` key) is
   consent-based. No unattended Accessibility grant channel exists on 27.
5. **The guest's own Screen Sharing service sidesteps TCC entirely.** Capture
   and input injection are performed by the guest's privileged system daemon,
   not by an SSH-session binary — no grants exist to obtain. tart's
   non-experimental `--vnc` mode is exactly this. It works headless: the host
   is a pure TCP client.

## Decision: three tiers **DECIDED**

- **Tier 1 — SSH channel** (exists): shell, file ops, everything non-GUI.
- **Tier 2 — guest Screen Sharing + host-side VNC client** (the default for
  GUI automation): enable the guest's Screen Sharing service and read/drive
  it from the host over TCP. Scope is staged: the first deliverable is
  **reworking the existing `screenshot` MCP tool** to fetch frames over the
  guest's Screen Sharing instead of running `screencapture` over SSH — that
  end-to-end capture is the test that decides whether the tier works at
  all. Input tools (`vm_click` / `vm_type`) follow only once capture is
  proven. No host windows, no host input events, no host TCC, no guest TCC.
  Coexists with the optional display window (`Views/VMDisplayWindowView.swift`,
  same auto-logged-in console session).
  **Status (2026-12-04):** capture is implemented and its RFB client is
  byte-verified, but macOS 27.2's screensharing daemon rejects legacy VNC
  password authentication outright (all four DES derivations, with
  correct password stores and service configs proven). See
  `docs/HANDOFF-screen-capture.md` for the evidence chain and the
  Apple-DH auth follow-up that replaces this tier's auth on 27.x.
- **Tier 3 — SIP-off image flavor** (opt-in, future): image-level
  `csrutil disable` during install + first-boot `TCC.db` writes for guests
  that are disposable CI scaffolding. Never the default: it breaks guest
  fidelity (an agent testing its app's permission flows gets a guest that
  lies), it is baked into the shared base image (every state inherits it,
  and states cannot re-enable SIP), and it carries per-OS-version grant
  drift.

## Post-setup steps

The complete app-run surface after the OS is installed. Step 0 is not an SSH
step — it is the one thing that must run before SSH exists; it stays in
`VMControllerService.boot` (`Services/VMControllerService.swift`).

| # | Step | Elevated | Idempotent probe |
|---|------|----------|------------------|
| 0 | Account + auto-login + Remote Login (VZ API, first boot) | — | provisioning is one-shot by design |
| 1 | Install managed SSH public key into `~/.ssh/authorized_keys` | no | key body already present in `authorized_keys` |
| 2 | Passwordless sudo drop-in `/etc/sudoers.d/vmcp-agent` (mode 0440) | yes | `test -f /etc/sudoers.d/vmcp-agent` |
| 3 | Enable Screen Sharing (launchctl screensharing + ARD kickstart) | yes | `launchctl print system/com.apple.screensharing` |
| 4 | Session hygiene: screensaver password off, display/system sleep off | yes | `pmset -g` / `defaults read` |

Step 1 is the prerequisite that lets every later step run with key auth
instead of the password/expect path. Step 4 is what keeps Tier 2 alive:
auto-login produces an unlocked console, but after the screensaver engages,
VNC input lands on a lock screen forever.

### Step registry

One `GuestProvisioningStep` value per row, following the existing
pure-command-constructor pattern (`Helpers/GuestSSH.swift`'s `sudoCommand`,
`Helpers/GuestScreenshot.swift`'s `captureCommand`):

```
id, requiresElevation, ordering
command() -> String     // pure, idempotent shell; unit-tested
check() -> String       // cheap probe; exit 0 means already done
failureHint: String     // surfaced on affected MCP operations
```

Step 1 authenticates with the managed password (expect driver); steps 2+ run
via `sudo -n` once step 2 has landed. Ordering falls out of that dependency.

### Trigger: proactive, retry, no lazy fallback **DECIDED**

After a successful `start`, a background task per state waits for SSH to answer
(the pieces exist: `GuestSSH.resolveGuestAddress` / DHCP lease lookup) and
then runs outstanding steps. Poll with backoff and a generous overall budget
(guest boot takes minutes). Each step gets a small fixed number of attempts;
a step that fails all attempts is recorded as failed and skipped — the task
moves on, matching the best-effort philosophy of first-boot provisioning.

On the **next** VM start the same task re-evaluates: `check()` probes are
cheap, so partially provisioned states self-heal without any special logic.

**No lazy fallback**: MCP tools never run provisioning steps inline. A tool
that needs a step which failed reports the failure hint instead. Failures are
logged to the debug system: `EventLogService.shared.log("Guest Provisioning", …)`
per failed step, with state name, step id, and the last error text — the
Settings → Debug tab is where users find out, never a modal.

### Persistence **DECIDED**

- **Per-state completion records**, persisted in the state's `state.json`
  (a `provisioning` field on `VMStateEntity`):
  `provisioning: {version, completed: [step ids], failed: {step: reason}}`.
  Fresh overlay ⇒ fresh home dir ⇒ steps genuinely re-run; "Reset to Fresh"
  clears the records with the overlay.
- **Per-image step definitions.** The default flavor ships steps 1–4.
  A future SIP-off flavor adds its TCC steps here. Bumping a
  flavor's version re-runs outstanding steps against the new definitions.
- States installed from macOS < 27 images have no managed account and no
  managed password; first-boot provisioning cannot have created them.
  Provisioning is not abandoned for them: every start runs a short SSH
  probe (`manualBootstrapProbeSeconds`) with the managed credentials, and
  once the user's manual bootstrap answers — account created, Remote Login
  enabled (see the `ssh_info` bootstrap hint) — the steps run and the
  record describes the state from then on. Until then the status is
  "not provisionable", with the existing manual bootstrap hint from
  `ssh_info` — not a failure.

### Failure surface

- `EventLogService` entry per failed attempt batch (component
  `guest-provisioning`).
- New MCP tool `provisioning_status` (per state, or all states): reports
  completed / pending / failed per step, plus the failure hints.
- MCP operations that require a failed step append that step's
  `failureHint` to their error text (the hint-attachment pattern
  `Helpers/GuestScreenshot.swift`'s `tccHint` uses today).

## Open items

- The RFB client for the `screenshot` rework only needs the framebuffer-read
  half first (handshake, Apple-DES auth, framebuffer updates); the input-event
  half arrives with `vm_click` / `vm_type`, after capture is proven.
- Screen Sharing enablement commands need validation against macOS 27 guests
  (the ARD `kickstart` route vs plain launchctl), including whether VNC
  control requires the legacy "VNC viewers may control screen" option.
- How `provisioning_status` reports while the SSH-wait task is still polling.

## Suggested exit criteria (fold into GOALS.md when implementation starts)

DONE WHEN:

- [ ] **The decisive test:** on a freshly provisioned state, the reworked
      `screenshot` tool captures the guest's screen over the guest's Screen
      Sharing — no host window, no guest TCC, no manual in-guest steps. The
      SSH `screencapture` path and its `tccHint` are retired.
- [ ] After starting a provisioned state, the four steps converge without any
      user action; `state.json` records completion; a second start re-runs
      nothing (probes only).
- [ ] A deliberately broken step (e.g. unreachable SSH) retries, then logs to
      `EventLogService` (visible in Settings → Debug) and is reported by
      `provisioning_status`; the next successful start self-heals it.
- [ ] Over MCP: `ssh_run` works with key auth on a fresh state (step 1
      landed).
- [x] Unit tests cover each step's `command()` and `check()` strings, the
      record bookkeeping, and the RFB wire-protocol pieces.
- [ ] macOS < 27 states report "not provisionable", not failed.
