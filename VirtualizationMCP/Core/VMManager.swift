import Combine
import Foundation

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
    }

    func runState(for stateID: UUID) -> VMRunState {
        controllers[stateID]?.runState ?? .idle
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
        try await controller.start(image: image, state: state)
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
