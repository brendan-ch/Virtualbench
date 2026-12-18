# AGENTS.md — Virtualbench

Guidance for AI agents (and humans) working in this repo. Read this before
making changes; it collects the traps we have actually hit.

## Project structure

- Xcode project uses the **new JSON project format** (`Virtualbench.xcodeproj/project.xcproj`), not `project.pbxproj`. Never hand-edit pbxproj.
- Source lives in `Virtualbench/` (folder reference — every `.swift` file in it is compiled into the app automatically; **no project-file edits needed** to add files, but also **no way to exclude a file**, so no two files may declare the same symbol, and duplicate `@main` builds break).
- Test sources live in `VirtualbenchTests/` (separate folder, separate target), split by the role of the thing under test, mirroring the app folders: `Stores/`, `Helpers/`, `Services/`, `ViewModels/`, plus `Support/` for the shared `LibraryStoreTestCase` fixture (subclass it for any test that needs a temp-directory `LibraryStore`).
- Files are organized **by role**; the type name states the role:
  - `Entities/` — data structures bound to the storage format; type names end
    in `-Entity` (`VMImageEntity`, `VMStateEntity`, `ExtraDiskEntity`,
    `LibraryEntity`). `LibraryError` is the domain error enum, not an entity.
    No DTO layer: the entities are plain `Codable` values with no logic, and
    the store persists them directly.
  - `Stores/` — loading/saving; names end in `Store`; created at the app root
    and injected (mostly by passing them into view inits, not environment).
  - `Helpers/` — pure functions inside `enum` namespaces.
  - `Services/` — runtime orchestrators (`VMManagerService`, `VMControllerService`,
    `EventLogService`) and the MCP stack (`MCPServerService`, `MCPService`,
    `ProjectExchangeService`, JSONRPC wire types).
  - `Views/` — one file per view; a view's file also declares its view model.
  - `App/` — the entry point only (`VirtualbenchApp.swift`).

## New-format project file traps

- `product-type` is written **without** the `com.apple.product-type.` prefix (e.g. `application`, `bundle.unit-test`).
- Target-level `build-settings` do **not** inherit project-level build settings; every target must redeclare what it needs (`SWIFT_VERSION`, `SDKROOT`, deployment target, …).
- Target dependencies in `dependencies` reference target **names**, not IDs.
- `CODE_SIGN_ENTITLEMENTS` = `Virtualbench/Virtualbench.entitlements`; the app needs `com.apple.security.virtualization` (Virtualization framework) and `com.apple.security.network.server` (listening TCP). Add entitlements with the Xcode MCP tool, but verify the file afterwards — the tool has silently not persisted additions.

## Build, test, verify

- `xcodebuild` CLI works; the shell is usable but **some commands are intermittently permission-denied** — retry with a simpler command (no pipes, no `$()` substitution) or use the Xcode MCP tools.
- Tests run with: `xcodebuild build -project Virtualbench.xcodeproj -target VirtualbenchTests -configuration Debug -sdk macosx -quiet` then `xcrun xctest build/Debug/VirtualbenchTests.xctest`.
- A single test runs with: `xcrun xctest -XCTest SuiteClass/testMethod build/Debug/VirtualbenchTests.xctest` (space-separated, not `-only-testing`).
- Do **not** try to make schemes testable by hand-writing `.xcscheme`/`.xctestplan` files — Xcode auto-generates schemes that shadow them and xcodebuild reports "not configured for the test action". The `xcrun xctest` path above is the reliable one.
- Network.framework trap in tests: an `NWListener` **without a `newConnectionHandler` never reaches `.ready`** — always set one before `start()`. Bind test listeners on loopback ports below the ephemeral range; port 0 gives an ephemeral port whose number is *not* reflected in the app's reported address (`127.0.0.1:0`).
- **Relaunch discipline (stale-instance trap):** the menu-bar app's quit guard refuses to quit while a VM is running, so relaunching via RunProject with a live VM leaves the OLD instance alive holding the VM and the MCP port 7717 while the NEW instance silently fails to bind — two app instances, `start_vm` answers "busy: already running", and the debugger is attached to the wrong one. To replace a running build, always: (1) `stop_vm` over MCP (port 7717) and wait for the VM to stop, (2) `xcode_StopProject` so the old app instance actually quits, (3) RunProject the new build, (4) confirm the MCP server answers before starting any VM. If an instance is already orphaned, stop its VM over its port and have the user quit it (the shell allowlist blocks `kill`).
- **Archive before done:** work is only declared done once the app **successfully archives** (e.g. `xcodebuild archive -project Virtualbench.xcodeproj -scheme Virtualbench -configuration Release -destination 'generic/platform=macOS' -archivePath build/Virtualbench.xcarchive`) — a Debug build or passing tests alone is not sufficient. The destination is required: without it xcodebuild picks iOS and fails to resolve `Virtualization`/`DiskImageKit`.
- Always `git commit` after every verified iteration (user asked for frequent commits).

## Swift concurrency (important)

- `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY = YES`: **everything is MainActor by default** unless marked otherwise.
- With `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY`, imports are not re-exported: `@Published`/`ObservableObject` require an explicit `import Combine`, and `@Observable` requires an explicit `import Observation` — even in files that import SwiftUI.
- Virtualization framework delegate methods are called on the VM's private queue — mark every `VZVirtualMachineDelegate` method `nonisolated` and hop back with `Task { @MainActor in ... }`.
- Keep heavy I/O (multi-GB disk image work) off the main actor: `Task.detached` for DiskImageKit stacking and the like.

## Virtualization framework specifics

- Max **2** macOS VMs run at once on Apple Silicon (system limit; `VZError.Code.virtualMachineLimitExceeded`). The app must enforce this itself; VZ errors only at start time.
- Architecture mirrors Apple's `sharedBaseImageSampleApp`: VM **image** = OS-only base disk (read-only) + hardware model; VM **state** = per-state ASIF **overlay** stacked on the base (DiskImageKit; on macOS 26 hosts DiskImageKit does not exist, so the overlay is an APFS copy-on-write clone of the base disk attached read-write, and `validateRawOverlayPair` rejects ASIF/"shdw"-format disks there; after a host upgrade to 27 those RAW clones are attached directly, since DiskImageKit cannot stack a layerless image), own machine identifier, RAM/CPU, extra disks, optional saved machine state (`.vzvmsave`).
- A saved machine state (`.vzvmsave`) is only valid on the exact disk it was saved with; VZ validates the *config*, not disk drift, so a restore over an overlay the guest wrote to after the save silently corrupts the guest (garbage file reads, wedged VM). Therefore: every save records the overlay's signature (size + mtime) in the catalog, and start only restores when the overlay still matches — stale or pre-signature saves are discarded with a warning and the state boots fresh. Suspend-to-disk (`stop_vm(save=true)`) is `pause()` → `saveMachineStateTo(url:)` → destructive `stop()` **without resuming**, freezing the overlay at the snapshot; the menu bar's standalone "Save state" checkpoint does pause → save → `resume()`, so its save is honored only until the guest writes again. Restore sequence: build identical config → check the signature → `restoreMachineStateFrom(url:)` → `resume()`; on restore failure delete the save and boot fresh. `validateSaveRestoreSupport()` at config-build time.
- `vm.stop` is **destructive** (no clean guest shutdown); graceful is `requestStop()`.
- A state's boot disk capacity ("base storage") is resizable from Edit State
  Sheet (or `edit_state base_storage_gib` over MCP) while the VM is stopped:
  `configureState` records `baseStorageSizeBytes` (nil = inherit the base
  image's size) grow-only (never below the base image or the overlay's
  current size; shrinking would cut off the guest's filesystem) and discards
  the saved machine state. The overlay grows at next start: DiskImageKit
  stacks `truncate(blockCount:)` the top layer (the topmost layer determines
  the stack's size); RAW clone overlays extend in place via file truncate.
- The grown space of an ALREADY-INSTALLED state is stranded: the image's
  partitioning was fixed at install time and the installer leaves a trailing
  `Apple_APFS_Recovery` partition the container cannot grow across
  (`diskutil` -69519, it cannot move partitions). Every relocation route was
  proven dead: the boot disk refuses raw writes while running ("Resource
  busy"), the kernel claims the `Apple_APFS_ISC` partition of any attached
  disk ("Media OS Use Only") so even a helper VM cannot raw-write it, and
  DiskImageKit has no raw sector I/O through a stack for host-side surgery.
  **Extra disks are the working way to add storage** to an installed state —
  and they attach as USB mass storage over XHCI: a second internal virtio
  disk wedges the guest's boot on a black screen (observed live on macOS
  27.2), while the same disk over USB boots and behaves like an external
  drive. Erasing the recovery partition frees the space but kills VZ
  recovery boots (`startUpFromMacOSRecovery` needs the partition). The app
  library lives in the sandbox container
  (`~/Library/Containers/com.brendanchen.VirtualizationMCP/…`), not plain
  Application Support.
- Editing a state invalidates its saved machine state — always discard the `.vzvmsave` when RAM/CPU/disks change.
- One stable virtiofs shared directory (Exchange root, tag `vmex`) is mounted into every VM; attach/detach projects by symlink inside it — never copy files, never restart the VM to re-share.

## UI

- Every view lives in its own file under `Views/`, and the view's **view model
  is a nested class in an extension of the view, named `ViewModel`**
  (`extension MyView { @Observable @MainActor final class ViewModel }`), so
  tests reference it as `MyView.ViewModel`.
- Dependencies (stores/services) flow through the view's `init` into the model
  (`_model = State(wrappedValue: ViewModel(...))`), never through the
  environment — except `ManagerView`, which still receives
  `.environmentObject(library)`/`.environmentObject(vmManager)`.
- Views render **exclusively from their view model**. Stores are
  `ObservableObject`, view models are `@Observable`; a view model mirrors the
  store state it renders (Combine subscriptions on `$library`,
  `$activeInstall`, `$controllers`, …) because Observation cannot track
  Combine properties. Bindings into model fields use a local
  `@Bindable var model = model` in `body`; bindings to a store's own fields
  with no logic (e.g. the settings port) may stay on the store directly
  via `@ObservedObject`.
- Pure presentation (colors, SF Symbol names) stays in the view; text
  composition and decisions belong to the view model.
- Error surfaces: stores throw `LibraryError`; view models surface
  `error.localizedDescription` in an observable error field; views render it.
  App-wide background errors go to `EventLogService.shared` (level `.error`).
- Add `#Preview` macros for every view; previews build realistic content from
  a temporary library (`previewLibrary()` in `Views/PreviewSupport.swift`),
  never from the user's real one.
- Previews fail with `UnsupportedProductTypeError` when the **active scheme is the test target** — previews only render under the app scheme (`Virtualbench`). Always check the active scheme before debugging preview errors.

## Hygiene

- Do not add code comments unless necessary; keep edits minimal.
- Never loosen a test or skip verification to force a green loop.
- Update `docs/GOALS.md` exit criteria only when they are genuinely wrong, and say so.
