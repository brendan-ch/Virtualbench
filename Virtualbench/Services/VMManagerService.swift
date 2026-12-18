import AppKit
import Combine
import Foundation
import Virtualization

/// Owns the running VM controllers. Enforces the Apple Silicon limit of two
/// concurrently running macOS VMs and ties session leases to state start.
@MainActor
final class VMManagerService: ObservableObject {
    static let maximumRunningVMs = 2
    static let defaultStopTimeout: TimeInterval = 30

    /// How a `stop(stateID:)` completed.
    enum VMStopOutcome: Equatable {
        /// The guest shut itself down after being asked over SSH.
        case guestShutdown
        /// The guest did not finish in time; the VM was destructively stopped.
        case forced
        /// SSH was unavailable, so only a plain stop request could be sent;
        /// the guest may show its shutdown confirmation dialog.
        case stopRequested
    }

    private let library: LibraryStore
    /// Proactive post-setup runs for started states; exposed read-only for
    /// the MCP status tool.
    private(set) var provisioning: GuestProvisioningService
    @Published private(set) var controllers: [UUID: VMControllerService] = [:]
    /// The published run-state mirror: `controllers` only publishes when the
    /// membership changes, never when a controller transitions between
    /// starting/running/paused/…, so view models track this map instead.
    @Published var runStates: [UUID: VMRunState] = [:]
    private var runStateCancellables: [UUID: AnyCancellable] = [:]

    init(library: LibraryStore) {
        self.library = library
        self.provisioning = GuestProvisioningService(library: library)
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
    /// A recovery boot targets recoveryOS instead of the installed volume and
    /// skips post-setup provisioning (recoveryOS answers no SSH).
    /// `attachStateDisk` boots another state's stacked boot disk as a
    /// secondary storage device — the helper-VM path that resizes a stopped
    /// state's boot disk (the target's own VM cannot repartition its boot
    /// disk: raw writes are blocked with "Resource busy" while it runs).
    func start(stateID: UUID,
               sessionID: String? = nil,
               recoveryBoot: Bool = false,
               attachStateDisk: UUID? = nil) async throws {
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard let image = library.image(withID: state.imageID) else {
            throw LibraryError.imageNotFound(state.imageID)
        }
        guard controllers[stateID]?.runState.isActive != true else {
            throw LibraryError.stateBusy(stateID, reason: "already running")
        }
        var attachedDiskName: String?
        var additionalAttachments: [VZStorageDeviceConfiguration] = []
        if let attachStateDisk {
            guard attachStateDisk != stateID else {
                throw LibraryError.stateBusy(stateID, reason: "a state cannot attach its own boot disk")
            }
            guard let attachedState = library.state(withID: attachStateDisk) else {
                throw LibraryError.stateNotFound(attachStateDisk)
            }
            guard controllers[attachStateDisk]?.runState.isActive != true else {
                throw LibraryError.stateBusy(attachStateDisk, reason: "the state to attach is running")
            }
            guard let attachedImage = library.image(withID: attachedState.imageID) else {
                throw LibraryError.imageNotFound(attachedState.imageID)
            }
            let attachment = try await VMConfigurationBuilder.makeBootDiskAttachment(
                image: attachedImage, state: attachedState, store: library)
            additionalAttachments = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]
            attachedDiskName = attachedState.name
        }
        guard runningCount < Self.maximumRunningVMs else {
            EventLogService.shared.log(
                "Virtualization",
                "Start rejected for state \(stateID.uuidString): at most "
                    + "\(Self.maximumRunningVMs) macOS VMs can run at the same time",
                level: .error, stateID: stateID)
            throw LibraryError.io("At most \(Self.maximumRunningVMs) macOS VMs can run at "
                                  + "the same time. Stop another state first.")
        }
        if let sessionID {
            do {
                try library.beginSession(stateID, sessionID: sessionID)
            } catch {
                EventLogService.shared.log(
                    "Library",
                    "Session lease for state \(stateID.uuidString) rejected for "
                        + "session \(sessionID): \(error.localizedDescription)",
                    level: .error, stateID: stateID)
                throw error
            }
        }

        let controller = controllers[stateID] ?? VMControllerService(stateID: stateID,
                                                              store: library,
                                                              manager: self)
        controllers[stateID] = controller
        trackRunState(of: controller, for: stateID)
        do {
            try await controller.start(image: image, state: state,
                                       recoveryBoot: recoveryBoot,
                                       additionalAttachments: additionalAttachments)
            if recoveryBoot {
                EventLogService.shared.log(
                    "Virtualization",
                    "Recovery boot for state \(stateID.uuidString); post-setup steps "
                        + "were skipped and run on the next normal start",
                    stateID: stateID)
            } else {
                provisioning.beginProvisioning(stateID: stateID)
            }
            if let attachedDiskName {
                EventLogService.shared.log(
                    "Virtualization",
                    "State \u{201C}\(attachedDiskName)\u{201D} was attached as a "
                        + "secondary disk to state \(stateID.uuidString)",
                    stateID: stateID)
            }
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
        let running = controllers.values.filter { $0.runState.isActive }
        EventLogService.shared.log("Virtualization",
                            "App terminating: requesting stop for \(running.count) "
                                + "running VM(s)")
        for controller in running {
            try? controller.requestStop()
        }
    }

    /// Stops a state's VM without triggering the guest's shutdown
    /// confirmation dialog: asks the guest over SSH to shut down now
    /// (`sudo shutdown -h now`), waits for it to finish, and falls back to the
    /// destructive host-side stop when it does not finish within `timeout`.
    /// When SSH is unavailable (paused or unprovisioned guests) only a plain
    /// stop request can be sent, which may prompt inside the guest.
    func stop(stateID: UUID, timeout: TimeInterval = 30) async throws -> VMStopOutcome {
        guard let controller = controllers[stateID] else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard controller.runState.isActive else {
            throw LibraryError.stateBusy(stateID, reason: "VM is not running")
        }
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        if controller.runState == .running, await askGuestToShutDown(state: state) {
            let deadline = Date().addingTimeInterval(timeout)
            while runState(for: stateID).isActive {
                guard Date() < deadline else {
                    if runState(for: stateID).isActive {
                        try await controller.forceStop()
                        EventLogService.shared.log("Virtualization",
                                            "Guest did not shut down in time; "
                                                + "force-stopped",
                                            level: .warning, stateID: stateID)
                        return .forced
                    }
                    return .guestShutdown
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            EventLogService.shared.log("Virtualization",
                                "Guest shut down cleanly after being asked over SSH",
                                stateID: stateID)
            return .guestShutdown
        }
        try controller.requestStop()
        EventLogService.shared.log("Virtualization",
                            "SSH was unavailable; a plain stop request was sent",
                            level: .warning, stateID: stateID)
        return .stopRequested
    }

    /// Runs the guest-side shutdown command. True when the guest accepted it;
    /// a clean shutdown cuts the SSH connection mid-session, so exit 255 is a
    /// normal result, while any other nonzero exit means the command did not
    /// run.
    private func askGuestToShutDown(state: VMStateEntity) async -> Bool {
        let managedPassword = try? library.guestCredentials.password()
        let keys: SSHKeyMaterial
        do {
            keys = try SSHKeyStore(baseDirectory: library.baseDirectory)
                .ensureKeyMaterial(password: managedPassword)
        } catch {
            return false
        }
        do {
            let result = try await GuestSSH.runElevatedCommand(
                state: state,
                user: GuestCredentialsStore.guestUsername,
                command: "/sbin/shutdown -h now",
                host: nil,
                password: nil,
                elevated: true,
                managedPassword: managedPassword,
                timeoutSeconds: 15,
                keys: keys)
            return result.exitCode == 0 || result.exitCode == 255
        } catch {
            return false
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

    /// Suspend-to-disk for stop(save=true): saves the machine state and
    /// stops the VM without resuming, freezing the overlay at the snapshot
    /// so the save stays restorable.
    func saveAndStop(stateID: UUID) async throws {
        guard let controller = controllers[stateID] else {
            throw LibraryError.stateNotFound(stateID)
        }
        try await controller.saveAndStop()
    }

    func controllerDidStop(stateID: UUID) {
        controllers[stateID] = nil
        runStates[stateID] = nil
        runStateCancellables.removeValue(forKey: stateID)?.cancel()
        provisioning.cancel(stateID: stateID)
    }

    /// Mirrors a controller's run-state transitions into `runStates`, the
    /// published map Observation-based view models track.
    func trackRunState(of controller: VMControllerService, for stateID: UUID) {
        runStateCancellables[stateID]?.cancel()
        runStates[stateID] = controller.runState
        runStateCancellables[stateID] = controller.$runState
            .sink { [weak self] runState in self?.runStates[stateID] = runState }
    }
}
