# VirtualizationMCP

Menu bar app that manages reusable macOS virtual environments for agents, built on
Apple's Virtualization framework (Apple silicon only).

## Concepts

- **VM image** — OS only. A base disk image (ASIF), the hardware model data, and a
  template auxiliary storage. Shared by many states, never written while states exist.
- **VM state** — a runnable environment derived from an image: CPU/RAM allocation,
  a per-state writable overlay layer stacked on the base image (DiskImageKit),
  its own machine identifier, extra disks, an optional saved machine state
  (`.vzvmsave`), and at most one active agentic session lease.
- Editing a state that has a saved machine state discards the save; the saved
  state is only valid for the exact configuration that produced it.

## Constraints

- At most **2** macOS VMs may run simultaneously on Apple silicon
  (system limit; see `VZError.Code.virtualMachineLimitExceeded`).
- One **active agentic session** per VM state at a time.
- Graphics device is always configured while a VM runs; viewing is optional.
- The active project's worktree is attached to a VM through a stable virtiofs
  shared directory (the "Exchange" root). Attaching/detaching a project creates
  or removes a symlink inside the Exchange folder — no file copies, no VM restart.

## Goals (goal-driven development)

### Goal 1 — CRUD for VM images and VM states
DONE WHEN:
- `xcode_BuildProject` (Debug, My Mac) succeeds.
- Unit tests pass covering: create/read/update/rename/delete for images and
  states, referential integrity (image in use cannot be deleted), artifact
  directories created/removed with records, catalog persistence round-trip.
- CRUD is usable from the manager window in the app.

### Goal 2 — Local MCP server + project upload
DONE WHEN:
- The app hosts an MCP server over Streamable HTTP (network-capable protocol,
  configurable port). The server always starts on the loopback interface;
  the user can switch the bind interface to the local network from settings.
  No bearer-token auth is used.
- `initialize`, `tools/list`, `tools/call` verified over HTTP end to end.
- `upload_project` accepts a base64 tar archive and materializes it under the
  Exchange directory (the agent harness may run on a different machine).
- `attach_project` / `detach_project` attach a local worktree or an uploaded
  project to a VM state via symlinks without copying files.

> Note: without auth, binding beyond loopback exposes VM control to anyone on
> the LAN; the loopback default keeps this opt-in.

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
    Projects/<name> -> <symlink to worktree or uploaded project>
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
