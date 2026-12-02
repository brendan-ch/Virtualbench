# AGENTS.md — VirtualizationMCP

Guidance for AI agents (and humans) working in this repo. Read this before
making changes; it collects the traps we have actually hit.

## Project structure

- Xcode project uses the **new JSON project format** (`VirtualizationMCP.xcodeproj/project.xcproj`), not `project.pbxproj`. Never hand-edit pbxproj.
- Source lives in `VirtualizationMCP/` (folder reference — every `.swift` file in it is compiled into the app automatically; **no project-file edits needed** to add files, but also **no way to exclude a file**, so no two files may declare the same symbol, and duplicate `@main` builds break).
- Test sources live in `VirtualizationMCPTests/` (separate folder, separate target).

## New-format project file traps

- `product-type` is written **without** the `com.apple.product-type.` prefix (e.g. `application`, `bundle.unit-test`).
- Target-level `build-settings` do **not** inherit project-level build settings; every target must redeclare what it needs (`SWIFT_VERSION`, `SDKROOT`, deployment target, …).
- Target dependencies in `dependencies` reference target **names**, not IDs.
- `CODE_SIGN_ENTITLEMENTS` = `VirtualizationMCP/VirtualizationMCP.entitlements`; the app needs `com.apple.security.virtualization` (Virtualization framework) and `com.apple.security.network.server` (listening TCP). Add entitlements with the Xcode MCP tool, but verify the file afterwards — the tool has silently not persisted additions.

## Build, test, verify

- `xcodebuild` CLI works; the shell is usable but **some commands are intermittently permission-denied** — retry with a simpler command (no pipes, no `$()` substitution) or use the Xcode MCP tools.
- Tests run with: `xcodebuild build -project VirtualizationMCP.xcodeproj -target VirtualizationMCPTests -configuration Debug -sdk macosx -quiet` then `xcrun xctest build/Debug/VirtualizationMCPTests.xctest`.
- Do **not** try to make schemes testable by hand-writing `.xcscheme`/`.xctestplan` files — Xcode auto-generates schemes that shadow them and xcodebuild reports "not configured for the test action". The `xcrun xctest` path above is the reliable one.
- Always `git commit` after every verified iteration (user asked for frequent commits).

## Swift concurrency (important)

- `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY = YES`: **everything is MainActor by default** unless marked otherwise.
- With `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY`, imports are not re-exported: `@Published`/`ObservableObject` require an explicit `import Combine` even in files that import SwiftUI.
- Virtualization framework delegate methods are called on the VM's private queue — mark every `VZVirtualMachineDelegate` method `nonisolated` and hop back with `Task { @MainActor in ... }`.
- Keep heavy I/O (multi-GB disk image work) off the main actor: `Task.detached` for DiskImageKit stacking and the like.

## Virtualization framework specifics

- Max **2** macOS VMs run at once on Apple Silicon (system limit; `VZError.Code.virtualMachineLimitExceeded`). The app must enforce this itself; VZ errors only at start time.
- Architecture mirrors Apple's `sharedBaseImageSampleApp`: VM **image** = OS-only base disk (read-only) + hardware model; VM **state** = per-state ASIF **overlay** stacked on the base (DiskImageKit), own machine identifier, RAM/CPU, extra disks, optional saved machine state (`.vzvmsave`).
- Save sequence: `pause()` → `saveMachineStateTo(url:)` → `resume()`. Restore sequence: build identical config → `restoreMachineStateFrom(url:)` → on success `resume()`, on failure delete the save and boot fresh. `validateSaveRestoreSupport()` at config-build time.
- `vm.stop` is **destructive** (no clean guest shutdown); graceful is `requestStop()`.
- Editing a state invalidates its saved machine state — always discard the `.vzvmsave` when RAM/CPU/disks change.
- One stable virtiofs shared directory (Exchange root, tag `vmex`) is mounted into every VM; attach/detach projects by symlink inside it — never copy files, never restart the VM to re-share.

## UI

- Every view lives in its own file under `App/Views/`.
- Add `#Preview` macros for every view; previews build realistic content from a temporary library (`PreviewSupport`), never from the user's real one.
- Previews fail with `UnsupportedProductTypeError` when the **active scheme is the test target** — previews only render under the app scheme (`VirtualizationMCP`). Always check the active scheme before debugging preview errors.
- Keep error surfaces uniform: store throws `LibraryError`; views show `error.localizedDescription` in an alert.

## Hygiene

- Do not add code comments unless necessary; keep edits minimal.
- Never loosen a test or skip verification to force a green loop.
- Update `docs/GOALS.md` exit criteria only when they are genuinely wrong, and say so.
