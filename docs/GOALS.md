# Virtualbench

Menu bar app that manages reusable macOS virtual environments for agents, built on
Apple's Virtualization framework (Apple silicon only).

## Concepts

- **VM image** — OS only. A base disk image (ASIF), the hardware model data, and a
  template auxiliary storage. Shared by many states, never written while states exist.
- **VM state** — a runnable environment derived from an image: CPU/RAM allocation,
  a per-state writable overlay layer stacked on the base image (DiskImageKit;
  macOS 26 hosts fall back to a copy-on-write clone of the base — DiskImageKit
  is macOS 27 only — and states created that way keep working on a 27 host
  via a direct read-write attachment of the clone),
  its own machine identifier, extra disks, an optional saved machine state
  (`.vzvmsave`), and at most one active agentic session lease.
- Editing a state that has a saved machine state discards the save; the saved
  state is only valid for the exact configuration that produced it.

## Constraints

- At most **2** macOS VMs may run simultaneously on Apple silicon
  (system limit; see `VZError.Code.virtualMachineLimitExceeded`).
- One **active agentic session** per VM state at a time.
- Graphics device is always configured while a VM runs; viewing is optional.
- The active project is attached to a VM through a stable virtiofs shared
  directory (the "Exchange" root). Attaching creates a relative symlink inside
  `Exchange/Projects` — for host directories, the directory is first cloned
  copy-on-write into `Exchange/Uploads` (APFS clone, no data duplication for
  unchanged blocks) because a symlink to a host path outside the Exchange root
  never resolves inside the guest. No VM restart.

## Goals (goal-driven development)

### Goal 1 — CRUD for VM images and VM states ✅ (verified)
DONE WHEN:
- [x] `xcodebuild build` (Debug, My Mac) succeeds.
- [x] Unit tests pass (27 tests): create/read/update/rename/delete for images
  and states, referential integrity (image in use cannot be deleted; image
  under install cannot be deleted), artifact directories created/removed with
  records, catalog persistence round-trip, corrupt-catalog quarantine, stale
  session-lease clearing, DiskImageKit overlay stacking on RAW and ASIF bases.
- [x] CRUD is usable from the manager window; image creation from a macOS
  restore image (download latest or local .ipsw) with install progress; VM
  start/stop/save/restore in the menu bar with max-2 enforcement.

### Goal 2 — Local MCP server + project upload ✅ (verified end to end)
DONE WHEN:
- [x] The app hosts an MCP server over Streamable HTTP (network-capable protocol,
  configurable port). The server always starts on the loopback interface;
  the user can switch the bind interface to the local network from settings.
  No bearer-token auth is used.
- [x] `initialize`, `tools/list`, `tools/call` verified over HTTP end to end
  (initialize → 200 + `Mcp-Session-Id`, notifications → 202, unknown method →
  -32601; endpoint `http://127.0.0.1:7717/mcp`).
- [x] `attach_project` / `detach_project` attach a project via a relative
  symlink: a host directory cloned copy-on-write into `Exchange/Uploads`
  first, or a project already materialized under `Exchange/Uploads`
  (verified over the wire; guest sees
  `/Volumes/vmex/Exchange/Projects/<name>`). Correction: the original "host
  worktree via symlink, no copies" claim was wrong — host-absolute symlink
  targets never resolve inside the guest, because the guest resolves virtiofs
  symlinks against its own filesystem; fixed in this branch.

### Goal 3 — Event log + agent-debuggable MCP tooling

The in-memory debug log stops being error-only: it records what is happening
with the VMs (lifecycle events, delegate callbacks, leases, MCP activity), and
agents can read it through a new MCP tool so they can debug themselves.

DONE WHEN:
- [x] `ErrorLogService` is renamed `EventLogService`; entries carry a level
  (`info` / `warning` / `error`) and an optional state ID; the ring capacity is
  raised well above the old 200 entries (1000); a redaction helper keeps
  passwords and `archive_base64` blobs out of logged text.
- [x] VM lifecycle events are logged: start attempt with a config summary
  (CPU/RAM/extra disks/saved-state presence), boot-vs-restore choice, restore
  fallback to fresh boot, pause/save/resume outcomes, `requestStop` /
  `forceStop`, guest-shutdown attempt results, and the stop outcome
  (`guestShutdown` / `forced` / `stopRequested`).
- [x] VZ delegate callbacks are logged: state transitions, `guestDidStop`,
  `didStopWithError`, and the previously-swallowed network-device disconnect.
- [x] Session lease begin/end and every MCP `tools/call` (tool name, sanitized
  arguments, outcome) are logged, along with server listener/connection events.
- [x] NSLog-only failure fallbacks (`LibraryStore` corrupt-catalog quarantine,
  metadata write failures, `SSHKeyStore` key mirroring) become log entries.
- [x] A new MCP tool `read_log` (filters: `level`, `component`, `since`,
  `limit`; default tail of ~100 entries) returns entries as JSON with ISO
  timestamps; verified over `tools/list` + `tools/call`.
- [x] The settings Debug tab renders a level badge per entry; Clear keeps
  working.
- [x] `xcodebuild build` succeeds and unit tests pass (142 tests, 0 failures).

### Goal 4 — Guest permissions & post-setup provisioning (design: `docs/PERMISSIONS-DESIGN.md`)
DONE WHEN:
- [ ] **The decisive test:** on a freshly provisioned state, the reworked
  `screenshot` tool captures the guest's screen over the guest's Screen
  Sharing — no host window, no guest TCC, no manual in-guest steps. The
  SSH `screencapture` path and its `tccHint` are retired.
- [ ] After starting a provisioned state, the four steps converge without any
  user action; the catalog records completion; a second start re-runs
  nothing (probes only).
- [ ] A deliberately broken step (e.g. unreachable SSH) retries, then logs to
  the event log (visible in Settings → Debug) and is reported by
  `provisioning_status`; the next successful start self-heals it.
- [ ] Over MCP: `ssh_run` works with key auth on a fresh state (step 1
  landed).
- [x] Unit tests cover each step's `command()` and `check()` strings, the
  record bookkeeping, and the RFB wire-protocol pieces.
- [ ] macOS < 27 states report "not provisionable", not failed.

## Dogfooding findings (2026-12-04): full Xcode install + macOS UI tests in a
# guest — see `docs/UI-TESTS-IN-GUEST.md` (attach_project symlink bug, SSH vs
# GUI-session launch requirement, Gatekeeper provisioning, save/restore ✅).

## On-disk layout

```
<base dir>/
  library.json            # catalog: images + states
  Images/<imageID>/
    image.json
    disk.asif             # base OS disk (ASIF or RAW import)
    HardwareModel.data
    AuxiliaryStorage.img  # template, copied per state
  States/<stateID>/
    state.json
    overlay.asif          # per-state writable layer over the base disk
    AuxiliaryStorage.img
    MachineIdentifier.data
    <extra disks>
    saved.vzvmsave
  Exchange/
    Uploads/<project>/    # materialized uploaded projects
    Projects/<name> -> ../Uploads/<project>   # the only shared root in the guest
```

Every VM mounts the Exchange root as one virtiofs shared directory
(tag `vmex`), so guests see projects at `/Volumes/vmex/...` without restarts.

## References

- Apple sample "Running macOS in a virtual machine on Apple silicon"
  (`sharedBaseImageSampleApp` — shared base image + per-VM overlays, DiskImageKit).
- Virtualization framework docs: save/restore (`saveMachineStateTo`,
  `restoreMachineStateFrom`, `validateSaveRestoreSupport`), shared directories,
  `VZError.Code.virtualMachineLimitExceeded`.
- `tart` and `tart-mcp`, UTM — implementation references.
