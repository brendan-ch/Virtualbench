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
    /// A recovery boot always boots fresh — restoring would ignore the
    /// recoveryOS request — and targets recoveryOS instead of the volume.
    func start(image: VMImageEntity,
               state: VMStateEntity,
               recoveryBoot: Bool = false,
               additionalAttachments: [VZStorageDeviceConfiguration] = []) async throws {
        guard !runState.isActive else {
            throw LibraryError.stateBusy(state.id, reason: "VM is already running or transitioning")
        }
        EventLogService.shared.log(
            "Virtualization",
            "Start requested for state \u{201C}\(state.name)\u{201D}: "
                + "\(state.cpuCount) CPU(s), \(state.memorySizeBytes) bytes memory, "
                + "\(state.extraDisks.count) extra disk(s), "
                + (state.savedStateFileName == nil
                    ? "no saved machine state"
                    : "saved machine state present")
                + (recoveryBoot ? ", macOS Recovery" : "")
                + (additionalAttachments.isEmpty ? "" : ", \(additionalAttachments.count) attached disk(s)"),
            stateID: state.id)
        runState = .starting
        do {
            let configuration = try await VMConfigurationBuilder.build(image: image,
                                                                       state: state,
                                                                       store: store!,
                                                                       additionalAttachments: additionalAttachments)
            let machine = VZVirtualMachine(configuration: configuration)
            machine.delegate = self
            self.machine = machine

            if recoveryBoot {
                EventLogService.shared.log("Virtualization", "Booting into macOS Recovery",
                                           stateID: state.id)
                try await boot(machine: machine, image: image, recoveryBoot: true)
            } else if let savedFileName = state.savedStateFileName,
               let store,
               FileManager.default.fileExists(
                   atPath: store.stateDirectory(state.id)
                       .appendingPathComponent(savedFileName).path),
               store.savedMachineStateMatchesOverlay(state.id) {
                try await restore(machine: machine, state: state, image: image)
            } else if let store, state.savedStateFileName != nil {
                EventLogService.shared.log("Virtualization",
                                    "Discarding the saved machine state: the overlay "
                                        + "changed since the save (or the save predates "
                                        + "signature tracking), so a restore would put a "
                                        + "stale memory image on a moved-on disk and "
                                        + "corrupt the guest",
                                    level: .warning, stateID: state.id)
                store.discardSavedMachineState(stateID: state.id)
                EventLogService.shared.log("Virtualization", "Booting fresh",
                                           stateID: state.id)
                try await boot(machine: machine, image: image)
            } else {
                EventLogService.shared.log("Virtualization", "Booting fresh",
                                           stateID: state.id)
                try await boot(machine: machine, image: image)
            }
            if runState == .starting {
                runState = .running
            }
        } catch {
            runState = .idle
            machine = nil
            EventLogService.shared.log("Virtualization",
                                "Start failed: \(error.localizedDescription)",
                                level: .error, stateID: state.id)
            throw error
        }
    }

    /// Boots the state's VM fresh. Fresh installs from macOS 27+ images are
    /// provisioned at first boot with the app-managed agent account: Remote
    /// Login enabled, automatic login, so agents need no in-guest setup.
    /// Hosts below macOS 27 cannot provision (the guest configuration
    /// protocol does not exist there); those guests boot unprovisioned and
    /// surface as "not provisionable" over MCP. A recovery boot targets
    /// recoveryOS instead and skips provisioning, which only applies to the
    /// installed volume's first boot.
    private func boot(machine: VZVirtualMachine, image: VMImageEntity,
                      recoveryBoot: Bool = false) async throws {
        let startOptions = VZMacOSVirtualMachineStartOptions()
        Self.applyRecoveryBoot(startOptions, recoveryBoot: recoveryBoot)
        if !recoveryBoot {
            do {
                if let store,
                   let password = try? store.guestCredentials.password() {
                    if #available(macOS 27.0, *) {
                        let provisioning = VZMacGuestProvisioningOptions()
                        provisioning.fullName = GuestCredentialsStore.guestFullName
                        provisioning.username = GuestCredentialsStore.guestUsername
                        provisioning.password = password
                        provisioning.logsInAutomatically = true
                        provisioning.enablesRemoteLogin = true
                        try startOptions.setGuestProvisioning(provisioning)
                    } else {
                        EventLogService.shared.log("Virtualization",
                                            "Guest provisioning requires macOS 27; "
                                            + "booting unprovisioned",
                                            level: .warning)
                    }
                }
            } catch {
                // Provisioning is best-effort: older SDKs, invalid credentials, or
                // unsupported guests just boot unprovisioned.
                NSLog("VirtualizationMCP: guest provisioning unavailable: \(error)")
                EventLogService.shared.log("Virtualization",
                                    "Guest provisioning unavailable: \(error.localizedDescription)",
                                    level: .warning)
            }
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

    /// Pure for tests: recovery boots ask VZ for recoveryOS instead of the
    /// installed volume; the flag is what `csrutil disable` typing depends on.
    static func applyRecoveryBoot(_ options: VZMacOSVirtualMachineStartOptions,
                                  recoveryBoot: Bool) {
        options.startUpFromMacOSRecovery = recoveryBoot
    }

    private func restore(machine: VZVirtualMachine, state: VMStateEntity, image: VMImageEntity) async throws {
        guard let store else { return }
        let savedURL = store.stateDirectory(state.id)
            .appendingPathComponent(state.savedStateFileName ?? "saved.vzvmsave")
        EventLogService.shared.log("Virtualization",
                            "Restoring saved machine state from \(savedURL.lastPathComponent)",
                            stateID: state.id)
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
                EventLogService.shared.log("Virtualization",
                                    "Resume after restore failed: \(error.localizedDescription)",
                                    level: .error, stateID: state.id)
                throw LibraryError.stateBusy(state.id,
                                             reason: "resume after restore failed: \(error.localizedDescription)")
            }
        } else {
            // The saved state no longer matches the disk; boot fresh instead.
            EventLogService.shared.log("Virtualization",
                                "Restore failed; falling back to a fresh boot",
                                level: .warning, stateID: state.id)
            do {
                try await boot(machine: machine, image: image)
            } catch {
                runState = .error("Boot after failed restore: \(error.localizedDescription)")
                EventLogService.shared.log("Virtualization",
                                    "Boot after failed restore: \(error.localizedDescription)",
                                    level: .error, stateID: state.id)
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
            EventLogService.shared.log("Virtualization", "Stop requested", stateID: stateID)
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
        EventLogService.shared.log("Virtualization", "Force stop requested", stateID: stateID)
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

        EventLogService.shared.log("Virtualization", "Saving machine state", stateID: stateID)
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
            EventLogService.shared.log("Virtualization",
                                "Machine state saved to saved.vzvmsave", stateID: stateID)
        } catch {
            // Recover the run-state machine before surfacing the error: get
            // back to running, or destructively stop a stuck paused VM.
            EventLogService.shared.log("Virtualization",
                                "Machine state save failed: \(error.localizedDescription)",
                                level: .error, stateID: stateID)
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

    /// Suspend-to-disk for stop(save=true): pause, save, then stop without
    /// resuming. A resumed guest writes to the overlay after the snapshot, so
    /// the save would no longer match the disk it must be restored onto;
    /// stopping from the paused state freezes the overlay at exactly the
    /// snapshot. The stop is destructive — the guest gets no shutdown chance,
    /// which is what freezing the disk requires.
    func saveAndStop() async throws {
        guard let machine, runState == .running else {
            throw LibraryError.stateBusy(stateID, reason: "VM must be running to save state")
        }
        guard let store else { return }

        EventLogService.shared.log("Virtualization", "Saving machine state", stateID: stateID)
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
            EventLogService.shared.log("Virtualization",
                                "Machine state saved to saved.vzvmsave; stopping without "
                                    + "resuming so the save stays valid for the next start",
                                stateID: stateID)
            runState = .stopping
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
            EventLogService.shared.log("Virtualization",
                                "Machine state save failed: \(error.localizedDescription)",
                                level: .error, stateID: stateID)
            do {
                try await resume()
                runState = .running
            } catch {
                try? await forceStop()
            }
            throw error
        }
    }

    private func handleStopped(reason: String?) {
        machine = nil
        if let reason {
            runState = .error(reason)
            EventLogService.shared.log("Virtualization", reason, level: .error, stateID: stateID)
        } else {
            runState = .idle
            EventLogService.shared.log("Virtualization", "VM stopped", stateID: stateID)
        }
        manager?.controllerDidStop(stateID: stateID)
    }
}

extension VMControllerService: VZVirtualMachineDelegate {
    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                    didTransitionToState state: VZVirtualMachine.State) {
        Task { @MainActor in
            EventLogService.shared.log("Virtualization",
                                "VM → \(Self.description(of: state))",
                                stateID: self.stateID)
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
            EventLogService.shared.log("Virtualization", "Guest shut itself down",
                                stateID: self.stateID)
            self.handleStopped(reason: nil)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine,
                                    networkDevice: VZNetworkDevice,
                                    attachmentWasDisconnectedWithError error: any Error) {
        // Transient; the framework reconnects during device resets and boots.
        Task { @MainActor in
            EventLogService.shared.log("Virtualization",
                                "Network device attachment disconnected: "
                                    + "\(error.localizedDescription)",
                                level: .warning, stateID: self.stateID)
        }
    }

    private static func description(of state: VZVirtualMachine.State) -> String {
        switch state {
        case .starting: return "starting"
        case .restoring: return "restoring"
        case .running: return "running"
        case .paused: return "paused"
        case .pausing: return "pausing"
        case .stopping: return "stopping"
        case .resuming: return "resuming"
        case .saving: return "saving"
        case .stopped: return "stopped"
        case .error: return "error"
        @unknown default: return "unknown"
        }
    }
}
