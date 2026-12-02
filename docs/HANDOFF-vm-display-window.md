# Handoff — VM Display Window feature

You are implementing the **VM display window** for VirtualizationMCP in a worktree.
Read `AGENTS.md` first — it lists the project's real traps (new JSON project
format, MainActor default isolation, how to run tests, scheme pitfalls). This
doc gives you the feature-specific context on top of that.

## Project state when you start

- Branch `main`, both planned goals done and verified (see `docs/GOALS.md`).
- Goal 1: CRUD for VM images and VM states; VM lifecycle (start / graceful stop /
  force stop / save / restore) driven from the menu bar; max **2** concurrently
  running macOS VMs enforced in `VMManager`; one agentic session lease per state.
- Goal 2: MCP server over Streamable HTTP on `http://127.0.0.1:7717/mcp`
  (loopback by default, LAN exposure opt-in in Settings), tools `list_images`,
  `list_states`, `start_vm`, `stop_vm`, `upload_project`, `attach_project`,
  `detach_project`, `list_projects`.
- Tests: 27 passing. Run with:
  `xcodebuild build -project VirtualizationMCP.xcodeproj -target VirtualizationMCPTests -configuration Debug -sdk macosx -quiet`
  then `xcrun xctest build/Debug/VirtualizationMCPTests.xctest`.

## Feature task

Add a live display window per running VM state using `VZVirtualMachineView`.

Requirements (from the product owner):

1. **Graphics are always active while a VM runs.** The display device is
   already configured in `VMConfigurationBuilder.build()` regardless of
   viewers. Your window must be *purely a viewer*: opening/closing it must
   never start, pause, or stop the VM.
2. A window per running state (up to 2 at once). Opening the same state's
   window twice should focus the existing one, not spawn duplicates.
3. Closing the window leaves the VM running; stopping the VM closes (or
   empties) the window gracefully.
4. The view must handle the VM transitioning states (starting/running/paused/
   stopped) without crashing — show a placeholder when the VM isn't running.

## Where to plug in

- `VirtualizationMCP/Core/VMController.swift` — holds the live
  `VZVirtualMachine` in `private(set) var machine: VZVirtualMachine?` (MainActor).
  Expose it read-only, e.g. `func displayMachine() -> VZVirtualMachine?`.
- `VirtualizationMCP/Core/VMManager.swift` — `@Published private(set) var
  controllers: [UUID: VMController]` drives the whole UI already; the menu bar
  re-renders off it. Add `func machine(for stateID: UUID) -> VZVirtualMachine?`.
- `VirtualizationMCP/App/MyApp.swift` — scenes live here. Add a
  `WindowGroup(id: "vm-display", for: UUID.self)` (or `Window` + `openWindow(value:)`)
  presenting the display view; call `openWindow(id:value:)` from the menu-bar row
  and/or a "Show Display" button in `ManagerView`'s `StateRow`.
- New view files go in `App/Views/`, **one view per file**, each with a
  `#Preview` (use `PreviewSupport.previewLibrary()` for fake data in previews).

## API facts you need

- `VZVirtualMachineView` is an `NSView`; wrap it with `NSViewRepresentable`.
  Set `view.virtualMachine = vm`, `automaticallyReconfiguresDisplay = true`,
  `capturesSystemKeys = true` (see Apple's `sharedBaseImageSampleApp`).
- macOS 26+ also offers `VZVirtualMachineViewAdaptor(virtualMachine:)`
  (sendable wrapper for SwiftUI). Either approach is fine; the plain
  representable is the well-trodden path.
- Display is configured as 1920×1200 @ 110 ppi in `VMConfigurationBuilder`.
- The `VZVirtualMachine` instance is replaced on every start — the view must
  not cache it across restarts. Derive it from `VMManager` (published), so the
  SwiftUI pipeline re-renders when `controllers` changes.
- When the VM stops, the controller is removed from `controllers`
  (`controllerDidStop`). Observe that in the window content: if
  `machine(for:)` is nil, show "VM is not running" and (optionally) call
  `dismissWindow` after a short delay.

## Suggested sketch

```swift
// App/Views/VMDisplayWindowView.swift
struct VMDisplayWindowView: View {
    let stateID: UUID
    @EnvironmentObject private var vmManager: VMManager

    var body: some View {
        if let vm = vmManager.machine(for: stateID) {
            VMDisplayView(machine: vm)
        } else {
            ContentUnavailableView("VM is not running", systemImage: "display")
        }
    }
}

struct VMDisplayView: NSViewRepresentable {
    let machine: VZVirtualMachine
    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        view.automaticallyReconfiguresDisplay = true
        view.capturesSystemKeys = true
        return view
    }
    func updateNSView(_ view: VZVirtualMachineView, context: Context) {
        if view.virtualMachine !== machine { view.virtualMachine = machine }
    }
}
```

`VZVirtualMachine` is not Sendable — everything above stays on the MainActor
(the project default), which is exactly where VZ view APIs want to be.

## Verification

- Build green: `xcodebuild build -project VirtualizationMCP.xcodeproj -scheme VirtualizationMCP -destination platform=macOS -configuration Debug -quiet`
- All tests still pass (`xcrun xctest` command above).
- Runtime check: run the app (`xcode_RunProject` Xcode-MCP tool works; `open` is
  shell-permission-gated), start a state, open the display window, resize it,
  close it, confirm the VM keeps running (menu-bar status stays green, and
  `list_states` over MCP still reports running). Stopping the VM must not leave
  a dead window.
- **You need a real installed VM image to see a guest desktop.** If none
  exists, use the manager UI: Images → "Download Latest macOS…" (multi-GB,
  ~10–30 min install) or import an existing base disk; then create a state and
  start it. A blank/failed state boot still exercises the placeholder paths.
- Commit after every verified iteration. Branch name: `feat/vm-display-window`.

## Watch-outs specific to this feature

- **Do not** gate VM lifetime on window existence — that violates requirement 1
  and the product owner has stated it twice.
- Window-per-state: SwiftUI `WindowGroup(for: UUID.self)` gives you one window
  per value if you use the value-based `openWindow`; a plain `Window(id:)` gives
  a single shared window — pick per requirement 2.
- The menu bar (`MenuBarContentView`) and manager (`StatesSectionView`) are the
  natural entry points; keep `StateRow`'s actions intact.
- `LSUIElement` is not set, so the app shows in the Dock during dev — normal.
- If you hit a build error about a missing symbol you just added, remember the
  folder reference compiles *every* Swift file in `VirtualizationMCP/` —
  duplicates break the build; deleted files must actually be gone from disk.
- Xcode previews: switch the active scheme to `VirtualizationMCP` (the app), not
  `VirtualizationMCPTests`, or previews fail with `UnsupportedProductTypeError`.

## Nice-to-haves if time remains

- "Reset to Fresh" action for a state: stop VM, delete `States/<id>/overlay.asif`,
  next start recreates the overlay — that's the reusable-environment reset path.
- Keep the display window title in sync: `<state name> — VirtualizationMCP`.
