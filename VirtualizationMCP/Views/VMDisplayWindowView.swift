import SwiftUI
import Virtualization

/// One display window per running VM state, opened explicitly from the menu
/// bar or the manager. Purely a viewer: it reads the live machine from the
/// VM manager and never starts, pauses, or stops anything. When the state's
/// VM stops, a placeholder appears and the window closes itself.
struct VMDisplayWindowView: View {
    let stateID: UUID
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var vmManager: VMManagerService
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var closeTask: Task<Void, Never>?

    private var machine: VZVirtualMachine? {
        vmManager.machine(for: stateID)
    }

    private var title: String {
        let name = library.state(withID: stateID)?.name ?? "Unknown State"
        return "\(name) \u{2014} VirtualizationMCP"
    }

    var body: some View {
        Group {
            if let machine {
                VMDisplayView(machine: machine)
            } else {
                ContentUnavailableView {
                    Label("VM is not running", systemImage: "display")
                } description: {
                    Text("The display closes itself when the VM stops. "
                         + "Start the state from the menu bar to see its screen again.")
                }
            }
        }
        .frame(minWidth: 640, minHeight: 400)
        .navigationTitle(title)
        .onChange(of: machine == nil) { _, stopped in
            if stopped {
                scheduleClose()
            } else {
                closeTask?.cancel()
                closeTask = nil
            }
        }
        .onAppear {
            if machine == nil { scheduleClose() }
        }
        .onDisappear {
            closeTask?.cancel()
            closeTask = nil
        }
    }

    /// Gives the stopped placeholder a moment on screen, then closes the
    /// window so no dead display lingers behind a stopped VM.
    private func scheduleClose() {
        closeTask?.cancel()
        closeTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled {
                dismissWindow(id: "vm-display", value: stateID)
            }
        }
    }
}

/// Bridges `VZVirtualMachineView` into SwiftUI. The machine instance is
/// replaced on every start, so `updateNSView` re-attaches whenever the
/// instance changes instead of caching it.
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
        if view.virtualMachine !== machine {
            view.virtualMachine = machine
        }
    }
}

#Preview("Display Window – Stopped") {
    VMDisplayWindowView(stateID: UUID())
        .environmentObject(previewLibrary())
        .environmentObject(VMManagerService(library: previewLibrary()))
        .frame(width: 900, height: 600)
}
