import AppKit
import Combine
import Foundation
import Virtualization

/// Owns the running VM controllers. Enforces the Apple Silicon limit of two
/// concurrently running macOS VMs and ties session leases to state start.
@MainActor
final class VMManager: ObservableObject {
    static let maximumRunningVMs = 2

    private let library: LibraryStore
    @Published private(set) var controllers: [UUID: VMController] = [:]

    init(library: LibraryStore) {
        self.library = library
        library.isStateRunning = { [weak self] stateID in
            self?.controllers[stateID]?.runState.isActive ?? false
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.prepareForTermination()
            }
        }
    }

    func runState(for stateID: UUID) -> VMRunState {
        controllers[stateID]?.runState ?? .idle
    }

    /// The live machine of a running state, or nil. Exposed for display
    /// windows only; it never starts or keeps a VM alive.
    func machine(for stateID: UUID) -> VZVirtualMachine? {
        controllers[stateID]?.displayMachine()
    }

    var runningCount: Int {
        controllers.values.filter { $0.runState.isActive }.count
    }

    /// Starts a state's VM. Optionally claims the single agentic session lease
    /// for the caller, which fails if another session already owns the state.
    func start(stateID: UUID, sessionID: String? = nil) async throws {
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard let image = library.image(withID: state.imageID) else {
            throw LibraryError.imageNotFound(state.imageID)
        }
        guard controllers[stateID]?.runState.isActive != true else {
            throw LibraryError.stateBusy(stateID, reason: "already running")
        }
        guard runningCount < Self.maximumRunningVMs else {
            throw LibraryError.io("At most \(Self.maximumRunningVMs) macOS VMs can run at "
                                  + "the same time. Stop another state first.")
        }
        if let sessionID {
            try library.beginSession(stateID, sessionID: sessionID)
        }

        let controller = controllers[stateID] ?? VMController(stateID: stateID,
                                                              store: library,
                                                              manager: self)
        controllers[stateID] = controller
        do {
            try await controller.start(image: image, state: state)
        } catch {
            // Never leave a lease held by a session whose start failed.
            if let sessionID {
                try? library.endSession(stateID, sessionID: sessionID)
            }
            throw error
        }
    }

    /// Best-effort graceful shutdown of every running VM; called on app
    /// termination. The guest may or may not finish before the process exits.
    func prepareForTermination() {
        for controller in controllers.values where controller.runState.isActive {
            try? controller.requestStop()
        }
    }

    func requestStop(stateID: UUID) throws {
        guard let controller = controllers[stateID] else {
            throw LibraryError.stateNotFound(stateID)
        }
        try controller.requestStop()
    }

    func forceStop(stateID: UUID) async throws {
        guard let controller = controllers[stateID] else {
            throw LibraryError.stateNotFound(stateID)
        }
        try await controller.forceStop()
    }

    func saveMachineState(stateID: UUID) async throws {
        guard let controller = controllers[stateID] else {
            throw LibraryError.stateNotFound(stateID)
        }
        try await controller.saveMachineState()
    }

    func controllerDidStop(stateID: UUID) {
        controllers[stateID] = nil
    }
}
