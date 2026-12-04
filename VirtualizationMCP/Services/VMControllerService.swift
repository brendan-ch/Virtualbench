import Combine
import Foundation
import Virtualization

/// The app-level view of a VM's lifecycle.
enum VMRunState: Equatable {
    case idle
    case starting
    case running
    case paused
    case stopping
    case error(String)

    var isActive: Bool {
        switch self {
        case .running, .paused, .starting, .stopping:
            return true
        case .idle, .error:
            return false
        }
    }
}

/// Wraps one `VZVirtualMachine` for a single VM state: start (boot or restore),
/// stop, and save. Delegate callbacks arrive on the VM's queue and are hopped
/// back to the main actor, where all of this class's API lives.
@MainActor
final class VMControllerService: NSObject {
    let stateID: UUID
    private(set) var machine: VZVirtualMachine?

    /// Read-only access to the live machine for display windows. Never
    /// triggers or gates the VM lifecycle: a window is purely a viewer.
    func displayMachine() -> VZVirtualMachine? {
        machine
    }
    /// Run-state transitions drive the manager's published `runStates` mirror;
    /// only this class mutates it, but tests drive transitions directly.
    @Published var runState: VMRunState = .idle

    private weak var store: LibraryStore?
    private weak var manager: VMManagerService?

    init(stateID: UUID, store: LibraryStore, manager: VMManagerService) {
        self.stateID = stateID
        self.store = store
        self.manager = manager
        super.init()
    }

    /// Boots the state's VM. If a saved machine state exists it is restored
    /// (falling back to a fresh boot if restore fails, per Apple's sample).
    func start(image: VMImageEntity, state: VMStateEntity) async throws {
        guard !runState.isActive else {
            throw LibraryError.stateBusy(state.id, reason: "VM is already running or transitioning")
        }
        runState = .starting
        do {
            let configuration = try await VMConfigurationBuilder.build(image: image,
                                                                       state: state,
                                                                       store: store!)
            let machine = VZVirtualMachine(configuration: configuration)
            machine.delegate = self
            self.machine = machine

            if let savedFileName = state.savedStateFileName,
               let store,
               FileManager.default.fileExists(
                   atPath: store.stateDirectory(state.id)
                       .appendingPathComponent(savedFileName).path) {
                try await restore(machine: machine, state: state, image: image)
            } else {
                try await boot(machine: machine, image: image)
            }
            if runState == .starting {
                runState = .running
            }
        } catch {
            runState = .idle
            machine = nil
            throw error
        }
    }

    /// Boots the state's VM fresh. Fresh installs from macOS 27+ images are
    /// provisioned at first boot with the app-managed agent account: Remote
    /// Login enabled, automatic login, so agents need no in-guest setup.
    private func boot(machine: VZVirtualMachine, image: VMImageEntity) async throws {
        let startOptions = VZMacOSVirtualMachineStartOptions()
        do {
            if let store,
               let password = try? store.guestCredentials.password() {
                let provisioning = VZMacGuestProvisioningOptions()
                provisioning.fullName = GuestCredentialsStore.guestFullName
                provisioning.username = GuestCredentialsStore.guestUsername
                provisioning.password = password
                provisioning.logsInAutomatically = true
                provisioning.enablesRemoteLogin = true
                try startOptions.setGuestProvisioning(provisioning)
            }
        } catch {
            // Provisioning is best-effort: older SDKs, invalid credentials, or
            // unsupported guests just boot unprovisioned.
            NSLog("VirtualizationMCP: guest provisioning unavailable: \(error)")
        }
        let startError: (any Error)? = await withCheckedContinuation { continuation in
            machine.start(options: startOptions) { error in
                continuation.resume(returning: error)
            }
        }
        if let startError {
            throw startError
        }
    }

    private func restore(machine: VZVirtualMachine, state: VMStateEntity, image: VMImageEntity) async throws {
        guard let store else { return }
        let savedURL = store.stateDirectory(state.id)
            .appendingPathComponent(state.savedStateFileName ?? "saved.vzvmsave")
        let restored: Bool = await withCheckedContinuation { continuation in
            machine.restoreMachineStateFrom(url: savedURL) { error in
                continuation.resume(returning: error == nil)
            }
        }
        if restored {
            do {
                try await withCheckedThrowingContinuation { continuation in
                    machine.resume { result in
                        switch result {
                        case .success: continuation.resume()
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                    }
                }
            } catch {
                // A restored-but-paused VM is a fully materialized zombie: stop
                // it and release the controller so the running count stays honest.
                store.discardSavedMachineState(stateID: state.id)
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    machine.stop { _ in continuation.resume() }
                }
                self.machine = nil
                manager?.controllerDidStop(stateID: stateID)
                runState = .error("Resume after restore failed: \(error.localizedDescription)")
                ErrorLogService.shared.log("Virtualization",
                                    "Resume after restore failed: \(error.localizedDescription)")
                throw LibraryError.stateBusy(state.id,
                                             reason: "resume after restore failed: \(error.localizedDescription)")
            }
        } else {
            // The saved state no longer matches the disk; boot fresh instead.
            do {
                try await boot(machine: machine, image: image)
            } catch {
                runState = .error("Boot after failed restore: \(error.localizedDescription)")
                ErrorLogService.shared.log("Virtualization",
                                    "Boot after failed restore: \(error.localizedDescription)")
            }
        }
        store.discardSavedMachineState(stateID: state.id)
    }

    /// Asks the guest to shut down; completion is observed via the delegate
    /// (`didTransitionToState(.stopped)` / `guestDidStop`).
    func requestStop() throws {
        guard let machine, runState == .running || runState == .paused else {
            throw LibraryError.stateBusy(stateID, reason: "VM is not running")
        }
        runState = .stopping
        do {
            try machine.requestStop()
        } catch {
            runState = .running
            throw LibraryError.stateBusy(stateID, reason: "Guest cannot be asked to stop: \(error.localizedDescription)")
        }
    }

    /// Destructive stop, bypassing the guest. Use only when a graceful stop
    /// does not complete.
    func forceStop() async throws {
        guard let machine, runState.isActive else {
            throw LibraryError.stateBusy(stateID, reason: "VM is not running")
        }
        let previousState = runState
        runState = .stopping
        do {
            try await withCheckedThrowingContinuation { continuation in
                machine.stop { error in
                    switch error {
                    case nil: continuation.resume()
                    case .some(let error): continuation.resume(throwing: error)
                    }
                }
            }
            runState = .idle
            self.machine = nil
            manager?.controllerDidStop(stateID: stateID)
        } catch {
            runState = previousState
            throw error
        }
    }

    /// Pauses the VM, writes its full machine state, then resumes running.
    /// The saved state is only valid for this exact configuration.
    func saveMachineState() async throws {
        guard let machine, runState == .running else {
            throw LibraryError.stateBusy(stateID, reason: "VM must be running to save state")
        }
        guard let store else { return }

        do {
            try await withCheckedThrowingContinuation { continuation in
                machine.pause { result in
                    switch result {
                    case .success: continuation.resume()
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
            }
            runState = .paused

            let saveURL = store.stateDirectory(stateID).appendingPathComponent("saved.vzvmsave")
            try await withCheckedThrowingContinuation { continuation in
                machine.saveMachineStateTo(url: saveURL) { error in
                    switch error {
                    case nil: continuation.resume()
                    case .some(let error): continuation.resume(throwing: error)
                    }
                }
            }
            try store.setSavedMachineState(stateID, fileName: "saved.vzvmsave")
            try await resume()
            runState = .running
        } catch {
            // Recover the run-state machine before surfacing the error: get
            // back to running, or destructively stop a stuck paused VM.
            do {
                try await resume()
                runState = .running
            } catch {
                try? await forceStop()
            }
            throw error
        }
    }

    private func resume() async throws {
        guard let machine else { return }
        try await withCheckedThrowingContinuation { continuation in
            machine.resume { result in
                switch result {
                case .success: continuation.resume()
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    private func handleStopped(reason: String?) {
        machine = nil
        if let reason {
            runState = .error(reason)
            ErrorLogService.shared.log("Virtualization", reason)
        } else {
            runState = .idle
        }
        manager?.controllerDidStop(stateID: stateID)
    }
}

extension VMControllerService: VZVirtualMachineDelegate {
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                    didTransitionToState state: VZVirtualMachine.State) {
        Task { @MainActor in
            switch state {
            case .starting, .restoring:
                if self.runState == .idle { self.runState = .starting }
            case .running:
                if self.runState != .stopping { self.runState = .running }
            case .paused, .pausing:
                if self.runState != .stopping { self.runState = .paused }
            case .stopping:
                self.runState = .stopping
            case .resuming, .saving:
                break
            case .stopped:
                self.handleStopped(reason: nil)
            case .error:
                self.handleStopped(reason: "The virtual machine encountered an unrecoverable error.")
            @unknown default:
                break
            }
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                    didStopWithError error: any Error) {
        Task { @MainActor in
            self.handleStopped(reason: error.localizedDescription)
        }
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in
            self.handleStopped(reason: nil)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                    networkDevice: VZNetworkDevice,
                                    attachmentWasDisconnectedWithError error: any Error) {
        // Transient; the framework reconnects during device resets and boots.
    }
}
