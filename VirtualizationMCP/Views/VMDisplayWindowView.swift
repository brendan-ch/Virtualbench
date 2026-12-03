import Combine
import Observation
import SwiftUI
import Virtualization

/// One display window per running VM state, opened explicitly from the menu
/// bar or the manager. Purely a viewer: it reads the live machine from the VM
/// manager and never starts, pauses, or stops anything. When the state's VM
/// stops, a placeholder appears and the window closes itself.
struct VMDisplayWindowView: View {
    let stateID: UUID
    @State private var model: ViewModel
    @Environment(\.dismissWindow) private var dismissWindow

    init(stateID: UUID, library: LibraryStore, vmManager: VMManagerService) {
        self.stateID = stateID
        _model = State(wrappedValue: ViewModel(stateID: stateID,
                                                library: library,
                                                vmManager: vmManager))
    }

    var body: some View {
        Group {
            if let machine = model.displayMachine() {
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
        .navigationTitle(model.title)
        .onChange(of: model.displayMachine() == nil) { _, stopped in
            if stopped {
                model.machineStopped {
                    dismissWindow(id: "vm-display", value: stateID)
                }
            } else {
                model.machineRunning()
            }
        }
        .onAppear {
            if model.displayMachine() == nil {
                model.machineStopped {
                    dismissWindow(id: "vm-display", value: stateID)
                }
            }
        }
        .onDisappear {
            model.viewGone()
        }
    }
}

extension VMDisplayWindowView {
    @Observable
    @MainActor
    final class ViewModel {
        /// How long the stopped placeholder stays on screen before the
        /// window closes itself. Tests set this to zero.
        var closeDelay: TimeInterval = 2
        private(set) var title: String
        private(set) var hasDisplay = false
        private(set) var closeTask: Task<Void, Never>?

        let stateID: UUID
        private let library: LibraryStore
        private let vmManager: VMManagerService
        private var dismiss: () -> Void = {}
        private var cancellables: Set<AnyCancellable> = []

        init(stateID: UUID, library: LibraryStore, vmManager: VMManagerService) {
            self.stateID = stateID
            self.library = library
            self.vmManager = vmManager
            title = Self.windowTitle(stateName: library.state(withID: stateID)?.name)
            hasDisplay = vmManager.machine(for: stateID) != nil
            library.$library
                .sink { [weak self] catalog in
                    guard let self else { return }
                    self.title = Self.windowTitle(
                        stateName: catalog.states.first(where: { $0.id == self.stateID })?.name)
                }
                .store(in: &cancellables)
            vmManager.$controllers
                .sink { [weak self] _ in
                    guard let self else { return }
                    self.hasDisplay = self.vmManager.machine(for: self.stateID) != nil
                }
                .store(in: &cancellables)
        }

        func displayMachine() -> VZVirtualMachine? {
            vmManager.machine(for: stateID)
        }

        static func windowTitle(stateName: String?) -> String {
            "\(stateName ?? "Unknown State") \u{2014} VirtualizationMCP"
        }

        /// Gives the stopped placeholder a moment on screen, then closes the
        /// window so no dead display lingers behind a stopped VM.
        func machineStopped(dismiss: @escaping () -> Void) {
            self.dismiss = dismiss
            scheduleClose()
        }

        func machineRunning() {
            closeTask?.cancel()
            closeTask = nil
        }

        func viewGone() {
            closeTask?.cancel()
            closeTask = nil
        }

        private func scheduleClose() {
            closeTask?.cancel()
            closeTask = Task {
                try? await Task.sleep(for: .seconds(closeDelay))
                if !Task.isCancelled {
                    dismiss()
                }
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
    let library = previewLibrary()
    return VMDisplayWindowView(stateID: library.library.states.first?.id ?? UUID(),
                               library: library,
                               vmManager: VMManagerService(library: library))
        .frame(width: 900, height: 600)
}
