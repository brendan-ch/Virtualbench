import Foundation

/// Runs the post-setup steps in a state's guest after a successful start:
/// waits for guest SSH to answer, probes every step, executes the
/// outstanding ones, and persists the outcome in the state's provisioning
/// record. Proactive only — MCP tools never provision inline; step
/// failures land in the debug log and are re-attempted on the next start,
/// while a stop mid-run cancels cleanly without recording anything.
@MainActor
final class GuestProvisioningService {
    static let sshWaitSeconds: TimeInterval = 15 * 60
    /// Short probe budget for pre-27 images: SSH only ever answers once the
    /// user has manually bootstrapped the managed account, so unlike a 27
    /// first boot there is nothing to wait out — the next start probes again.
    static let manualBootstrapProbeSeconds: TimeInterval = 2 * 60
    static let pollInterval: TimeInterval = 10
    static let stepAttempts = 3
    static let stepRetryDelay: TimeInterval = 3
    static let commandTimeoutSeconds = 60

    private let library: LibraryStore
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(library: LibraryStore) {
        self.library = library
    }

    func isProvisioning(_ stateID: UUID) -> Bool {
        tasks[stateID] != nil
    }

    /// Starts the proactive provisioning run for a state. At most one run
    /// per state; a new run replaces and cancels an older one.
    func beginProvisioning(stateID: UUID) {
        tasks[stateID]?.cancel()
        tasks[stateID] = Task { [weak self] in
            await self?.provision(stateID: stateID)
            if !Task.isCancelled {
                self?.tasks.removeValue(forKey: stateID)
            }
        }
    }

    /// Cancels a state's run without recording anything; a guest that stops
    /// mid-run must not be reported as failed.
    func cancel(stateID: UUID) {
        tasks.removeValue(forKey: stateID)?.cancel()
    }

    // MARK: - Pure record logic (unit-tested)

    /// True when the image's guest supports first-boot provisioning (macOS
    /// 27+). False when it definitively predates it. Nil when the guest
    /// version is unknown (imported disks) — attempt anyway.
    static func provisionable(imageVersion: String?) -> Bool? {
        guard let imageVersion,
              let major = Int(imageVersion.split(separator: ".").first ?? "") else {
            return nil
        }
        return major >= 27
    }

    /// How long to wait for guest SSH before giving up on this start. Pre-27
    /// images never auto-start SSH (first-boot provisioning created it on
    /// 27); their SSH only answers once the user has manually bootstrapped
    /// the managed account, so a short probe keeps unbootstrapped states
    /// cheap while still catching a bootstrap made during the boot window.
    static func probeBudget(imageVersion: String?) -> TimeInterval {
        provisionable(imageVersion: imageVersion) == false
            ? manualBootstrapProbeSeconds
            : sshWaitSeconds
    }

    /// Whether provisioning_status reports the state as not provisionable:
    /// a pre-27 image with no recorded provisioning progress. Once the
    /// manual bootstrap has been detected and steps ran, the record — not
    /// the image version — describes the state.
    static func reportsNotProvisionable(imageVersion: String?,
                                        record: ProvisioningEntity?) -> Bool {
        guard provisionable(imageVersion: imageVersion) == false else { return false }
        guard let record else { return true }
        return record.completed.isEmpty && record.failed.isEmpty
    }

    static func completing(_ record: ProvisioningEntity?,
                           stepID: String) -> ProvisioningEntity {
        var record = record ?? ProvisioningEntity()
        record.version = GuestProvisioningSteps.flavorVersion
        if !record.completed.contains(stepID) {
            record.completed.append(stepID)
        }
        record.failed.removeValue(forKey: stepID)
        return record
    }

    static func failing(_ record: ProvisioningEntity?,
                        stepID: String,
                        reason: String) -> ProvisioningEntity {
        var record = record ?? ProvisioningEntity()
        record.version = GuestProvisioningSteps.flavorVersion
        // A step whose check and command both fail is not completed, even if
        // an earlier run recorded it so; revoke the stale mark so the
        // record can self-heal instead of masking the failure.
        record.completed.removeAll { $0 == stepID }
        record.failed[stepID] = String(reason.prefix(300))
        return record
    }

    /// The single record transition after one step's command attempts:
    /// success completes (clearing any prior failure), failure revokes any
    /// completion and records the reason. One step, one transition — the
    /// caller cannot emit a failure for a step that succeeded.
    static func outcome(_ record: ProvisioningEntity?,
                        stepID: String,
                        commandSucceeded: Bool,
                        lastReason: String) -> ProvisioningEntity {
        if commandSucceeded {
            return completing(record, stepID: stepID)
        }
        return failing(record, stepID: stepID, reason: lastReason)
    }

    // MARK: - Run

    private func provision(stateID: UUID) async {
        guard let state = library.state(withID: stateID),
              let image = library.image(withID: state.imageID) else { return }
        let legacyImage = Self.provisionable(imageVersion: image.macOSVersion) == false
        guard let password = try? library.guestCredentials.password() else {
            EventLogService.shared.log(
                "Guest Provisioning",
                "\(state.name): no managed guest password; post-setup steps were not run",
                level: .warning, stateID: stateID)
            return
        }
        let keyStore = SSHKeyStore(baseDirectory: library.baseDirectory)
        let keys: SSHKeyMaterial
        let publicKey: String
        do {
            keys = try keyStore.ensureKeyMaterial(password: password)
            publicKey = try keyStore.publicKeyBody()
        } catch {
            EventLogService.shared.log(
                "Guest Provisioning",
                "\(state.name): managed SSH key unavailable; post-setup steps were not run",
                level: .warning, stateID: stateID)
            return
        }

        EventLogService.shared.log(
            "Guest Provisioning",
            "\(state.name): starting post-setup provisioning",
            stateID: stateID)
        guard await waitForSSH(state: state, keys: keys, password: password,
                               budget: Self.probeBudget(imageVersion: image.macOSVersion)) else {
            if Task.isCancelled { return }
            if legacyImage {
                EventLogService.shared.log(
                    "Guest Provisioning",
                    "\(state.name): managed account not reachable yet — bootstrap it manually "
                        + "(see ssh_info); probing again on the next start",
                    stateID: stateID)
            } else {
                EventLogService.shared.log(
                    "Guest Provisioning",
                    "\(state.name): guest SSH did not become reachable within "
                        + "\(Int(Self.sshWaitSeconds / 60)) minutes; post-setup steps were not run",
                    level: .error, stateID: stateID)
            }
            return
        }
        EventLogService.shared.log(
            "Guest Provisioning",
            "\(state.name): guest SSH reachable; probing post-setup steps",
            stateID: stateID)

        let steps = GuestProvisioningSteps.all(
            state: state,
            publicKey: publicKey,
            guestUsername: GuestCredentialsStore.guestUsername)
        var record: ProvisioningEntity
        if let existing = state.provisioning,
           existing.version == GuestProvisioningSteps.flavorVersion {
            record = existing
        } else {
            record = ProvisioningEntity(version: GuestProvisioningSteps.flavorVersion)
        }

        for step in steps {
            if Task.isCancelled { return }
            if let probe = try? await run(step.check, elevated: step.requiresElevation,
                                          state: state, keys: keys, password: password) {
                if Task.isCancelled { return }
                if probe.exitCode == 0 {
                    if !record.completed.contains(step.id) {
                        record = Self.completing(record, stepID: step.id)
                        persist(record, for: stateID)
                    }
                    EventLogService.shared.log(
                        "Guest Provisioning",
                        "\(state.name): step '\(step.id)' already completed (probe)",
                        stateID: stateID)
                    continue
                }
            }
            var commandSucceeded = false
            var lastReason = "probe failed"
            for _ in 1...Self.stepAttempts {
                if Task.isCancelled { return }
                do {
                    let result = try await run(step.command, elevated: step.requiresElevation,
                                              state: state, keys: keys, password: password)
                    if Task.isCancelled { return }
                    if result.exitCode == 0 {
                        commandSucceeded = true
                        break
                    }
                    lastReason = result.stderr.isEmpty
                        ? "exit code \(result.exitCode)" : result.stderr
                } catch {
                    lastReason = error.localizedDescription
                }
                try? await Task.sleep(nanoseconds: UInt64(Self.stepRetryDelay) * 1_000_000_000)
            }
            if Task.isCancelled { return }
            // One transition per step: a same-run success must never be
            // followed by a failure entry (measured live: an unconditional
            // failure recording once revoked the completion the bake had
            // just written).
            record = Self.outcome(record, stepID: step.id,
                                  commandSucceeded: commandSucceeded,
                                  lastReason: lastReason)
            persist(record, for: stateID)
            if commandSucceeded {
                EventLogService.shared.log(
                    "Guest Provisioning",
                    "\(state.name): step '\(step.id)' completed",
                    stateID: stateID)
            } else {
                EventLogService.shared.log(
                    "Guest Provisioning",
                    "\(state.name): step '\(step.id)' failed after \(Self.stepAttempts) attempts — "
                        + "\(step.failureHint) (\(String(lastReason.prefix(200))))",
                    level: .error, stateID: stateID)
            }
        }
        EventLogService.shared.log(
            "Guest Provisioning",
            "\(state.name): post-setup provisioning finished — "
                + "\(record.completed.count)/\(steps.count) steps completed"
                + (record.failed.isEmpty ? "" : ", \(record.failed.count) failed: "
                    + record.failed.keys.sorted().joined(separator: ", ")),
            level: record.failed.isEmpty ? .info : .warning,
            stateID: stateID)
    }

    /// Polls until the guest answers SSH with either auth mode, within the
    /// given budget (the full boot budget for 27 guests, a short manual-
    /// bootstrap probe for pre-27 images). Times out as `false` so the
    /// caller never runs steps against an unreachable guest.
    private func waitForSSH(state: VMStateEntity,
                            keys: SSHKeyMaterial,
                            password: String,
                            budget: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        while Date() < deadline {
            if Task.isCancelled { return false }
            do {
                let result = try await GuestSSH.runElevatedCommand(
                    state: state, user: GuestCredentialsStore.guestUsername,
                    command: "true", host: nil, password: nil, elevated: false,
                    managedPassword: password, timeoutSeconds: 15, keys: keys)
                if result.exitCode == 0 { return true }
            } catch { }
            do {
                try await Task.sleep(nanoseconds: UInt64(Self.pollInterval) * 1_000_000_000)
            } catch { return false }
        }
        return false
    }

    private func run(_ command: String,
                     elevated: Bool,
                     state: VMStateEntity,
                     keys: SSHKeyMaterial,
                     password: String) async throws -> GuestSSHResult {
        try await GuestSSH.runElevatedCommand(
            state: state, user: GuestCredentialsStore.guestUsername,
            command: command, host: nil, password: nil, elevated: elevated,
            managedPassword: password, timeoutSeconds: Self.commandTimeoutSeconds,
            keys: keys)
    }

    private func persist(_ record: ProvisioningEntity, for stateID: UUID) {
        do {
            try library.recordProvisioning(stateID, record: record)
        } catch {
            EventLogService.shared.log(
                "Guest Provisioning",
                "could not persist the provisioning record for state \(stateID): "
                    + error.localizedDescription,
                level: .error, stateID: stateID)
        }
    }
}
