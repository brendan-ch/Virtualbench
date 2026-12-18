import Foundation

/// Implements the MCP protocol surface over JSON-RPC: initialize handshake,
/// ping, tools/list, tools/call. Tool implementations act on the library, the
/// VM manager and the project exchange.
@MainActor
final class MCPService {
    static let protocolVersion = "2025-06-18"
    static let serverName = "VirtualizationMCP"

    private let library: LibraryStore
    private let vmManager: VMManagerService
    private let exchange: ProjectExchangeService
    private let sshKeys: SSHKeyStore

    init(library: LibraryStore, vmManager: VMManagerService, exchange: ProjectExchangeService) {
        self.library = library
        self.vmManager = vmManager
        self.exchange = exchange
        self.sshKeys = SSHKeyStore(baseDirectory: library.baseDirectory)
    }

    /// Handles one incoming JSON-RPC message. Returns nil for notifications
    /// (messages without an id that require no reply).
    func handle(_ payload: Data) async -> JSONRPCResponse? {
        guard let request = try? JSONDecoder().decode(JSONRPCRequest.self, from: payload) else {
            return JSONRPCResponse.failure(id: nil, code: -32700, message: "Parse error")
        }
        return await handle(request: request)
    }

    func handle(request: JSONRPCRequest) async -> JSONRPCResponse? {
        switch request.method {
        case "initialize":
            return initialize(request)
        case "ping":
            return .success(id: request.id, .object([:]))
        case "tools/list":
            return toolsList(request)
        case "tools/call":
            return await toolsCall(request)
        default:
            guard request.id != nil else { return nil }
            return .failure(id: request.id, code: -32601,
                            message: "Method not found: \(request.method)")
        }
    }

    private func initialize(_ request: JSONRPCRequest) -> JSONRPCResponse {
        let requestedVersion = request.params?.objectValue?["protocolVersion"]?.stringValue
        let version = (requestedVersion != nil) ? requestedVersion! : Self.protocolVersion
        let result: JSONValue = .object([
            "protocolVersion": .string(version),
            "capabilities": .object([
                "tools": .object(["listChanged": .bool(false)]),
            ]),
            "serverInfo": .object([
                "name": .string(Self.serverName),
                "version": .string("1.0"),
            ]),
        ])
        return .success(id: request.id, result)
    }

    private func toolsList(_ request: JSONRPCRequest) -> JSONRPCResponse {
        let tools: [JSONValue] = MCPTool.all.map { tool in
            .object([
                "name": .string(tool.name),
                "description": .string(tool.description),
                "inputSchema": tool.inputSchema,
            ])
        }
        return .success(id: request.id, .object(["tools": .array(tools)]))
    }

    private func toolsCall(_ request: JSONRPCRequest) async -> JSONRPCResponse? {
        guard let params = request.params?.objectValue,
              let name = params["name"]?.stringValue else {
            return .failure(id: request.id, code: -32602,
                            message: "tools/call requires a tool name")
        }
        guard let tool = MCPTool.all.first(where: { $0.name == name }) else {
            return .failure(id: request.id, code: -32602,
                            message: "Unknown tool: \(name)")
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        EventLogService.shared.log("MCP",
                            "Tool call: \(name)(\(Self.sanitized(arguments)))")

        do {
            let content = try await run(tool: tool, arguments: arguments)
            EventLogService.shared.log("MCP", "Tool \(name) completed")
            return .success(id: request.id, .object([
                "content": .array(content),
                "isError": .bool(false),
            ]))
        } catch {
            let text = (error as? LibraryError)?.errorDescription
                ?? error.localizedDescription
            EventLogService.shared.log("MCP",
                                "Tool \(name) failed: \(text)",
                                level: .error)
            return .success(id: request.id, .object([
                "content": .array([.object([
                    "type": .string("text"),
                    "text": .string(text),
                ])]),
                "isError": .bool(true),
            ]))
        }
    }

    /// Renders tool-call arguments for the log with secrets (guest
    /// passwords) replaced by placeholders.
    private static func sanitized(_ arguments: [String: JSONValue]) -> String {
        arguments.sorted { $0.key < $1.key }.map { key, value in
            let rendered: String
            if key == "password" {
                rendered = "<redacted>"
            } else {
                let text = value.stringValue ?? value.encodedString
                rendered = text.count > 120
                    ? "\"\(text.prefix(120))…\"" : text
            }
            return "\(key)=\(rendered)"
        }
        .joined(separator: ", ")
    }

    // MARK: - Tool execution

    private func run(tool: MCPTool, arguments: [String: JSONValue]) async throws -> [JSONValue] {
        switch tool {
        case .listImages: return textContent(try runListImages())
        case .listStates: return textContent(try runListStates())
        case .createState: return textContent(try runCreateState(arguments))
        case .editState: return textContent(try runEditState(arguments))
        case .completeGrowth: return textContent(try await runCompleteGrowth(arguments))
        case .duplicateState: return textContent(try runDuplicateState(arguments))
        case .deleteState: return textContent(try runDeleteState(arguments))
        case .startVM: return textContent(try await runStartVM(arguments))
        case .stopVM: return textContent(try await runStopVM(arguments))
        case .attachProject: return textContent(try await runAttachProject(arguments))
        case .detachProject: return textContent(try runDetachProject(arguments))
        case .listProjects: return textContent(try runListProjects())
        case .sshRun: return textContent(try await runSSHRun(arguments))
        case .sshInfo: return textContent(try await runSSHInfo(arguments))
        case .vmIP: return textContent(try await runVMIP(arguments))
        case .screenshot: return try await runScreenshot(arguments)
        case .readLog: return textContent(try runReadLog(arguments))
        case .provisioningStatus: return textContent(try runProvisioningStatus(arguments))
        case .debugRecoveryBoot: return textContent(try await runDebugRecoveryBoot(arguments))
        case .uiElements: return textContent(try await runUIElements(arguments))
        case .uiPress: return textContent(try await runUIPress(arguments))
        case .uiType: return textContent(try await runUIType(arguments))
        case .instructions: return textContent(try runInstructions())
        }
    }

    private func textContent(_ text: String) -> [JSONValue] {
        [.object(["type": .string("text"), "text": .string(text)])]
    }

    private func runListImages() throws -> String {
        let images = library.library.images.map { image -> JSONValue in
            var entry: [String: JSONValue] = [
                "id": .string(image.id.uuidString),
                "name": .string(image.name),
                "created_at": .string(iso(image.createdAt)),
            ]
            if let version = image.macOSVersion {
                entry["macos_version"] = .string(version)
            }
            return .object(entry)
        }
        return JSONValue.array(images).encodedString
    }

    private func runListStates() throws -> String {
        let states = library.library.states.map { state -> JSONValue in
            .object([
                "id": .string(state.id.uuidString),
                "name": .string(state.name),
                "image_id": .string(state.imageID.uuidString),
                "cpu_count": .number(Double(state.cpuCount)),
                "memory_bytes": .number(Double(state.memorySizeBytes)),
                "extra_disks": .number(Double(state.extraDisks.count)),
                "has_saved_state": .bool(state.savedStateFileName != nil),
                "active_session": state.activeSessionID.map { .string($0) } ?? .null,
                "running": .bool(vmManager.runState(for: state.id).isActive),
                "guest_mount_hint": .string("The mount-exchange provisioning step mounts "
                                            + "the Exchange share in the guest at "
                                            + "/Volumes/vmex/Exchange after start"),
            ])
        }
        return JSONValue.array(states).encodedString
    }

    private func runCreateState(_ arguments: [String: JSONValue]) throws -> String {
        let imageID = try uuidArgument(arguments["image_id"])
        let name = try stringArgument(arguments["name"], "name")
        let state = try library.createState(
            fromImage: imageID,
            name: name,
            cpuCount: arguments["cpu_count"]?.intValue ?? 4,
            memorySizeBytes: Self.gibBytes(arguments["memory_gib"] ?? .number(8)))
        return stateEntry(state).encodedString
    }

    private func runEditState(_ arguments: [String: JSONValue]) throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        if let name = arguments["name"] {
            try library.renameState(stateID, to: name.stringValue ?? "")
        }
        if let notes = arguments["notes"]?.stringValue {
            try library.updateState(stateID, notes: notes)
        }
        if let gib = arguments["base_storage_gib"]?.doubleValue {
            // Grow-only and stopped-only, enforced by configureState; the
            // current resource allocation is passed through untouched.
            let bytes = Int64(min(max(gib, 1), 8192) * 1_073_741_824)
            try library.configureState(
                stateID,
                cpuCount: state.cpuCount,
                memorySizeBytes: state.memorySizeBytes,
                extraDisks: state.extraDisks,
                baseStorageSizeBytes: bytes)
            EventLogService.shared.log("MCP",
                                "edit_state: base storage of state \(stateID) set to "
                                    + "\(bytes) bytes; the container completes on the next start",
                                stateID: stateID)
        }
        return stateEntry(library.state(withID: stateID) ?? state).encodedString
    }

    private func runDuplicateState(_ arguments: [String: JSONValue]) throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        let copy = try library.duplicateState(stateID, name: arguments["name"]?.stringValue)
        return stateEntry(copy).encodedString
    }

    private func runDeleteState(_ arguments: [String: JSONValue]) throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        try library.deleteState(stateID)
        return "VM state \u{201C}\(state.name)\u{201D} (\(stateID.uuidString)) was deleted."
    }

    /// One state as a JSON entry for tool responses.
    private func stateEntry(_ state: VMStateEntity) -> JSONValue {
        .object([
            "id": .string(state.id.uuidString),
            "name": .string(state.name),
            "image_id": .string(state.imageID.uuidString),
            "cpu_count": .number(Double(state.cpuCount)),
            "memory_bytes": .number(Double(state.memorySizeBytes)),
            "extra_disks": .number(Double(state.extraDisks.count)),
            "has_saved_state": .bool(state.savedStateFileName != nil),
        ])
    }

    /// GiB to bytes with clamping so an extreme agent-provided value can
    /// never trap on `UInt64(Double)` overflow (mirrors CreateStateSheet).
    private static func gibBytes(_ value: JSONValue) -> UInt64 {
        let giB = value.doubleValue ?? 8
        return UInt64((min(max(0.5, giB), 2048)) * 1_073_741_824)
    }

    private func runStartVM(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        try await vmManager.start(stateID: stateID, sessionID: arguments["session_id"]?.stringValue)
        return "VM state \(stateID.uuidString) is running."
    }

    private func runStopVM(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        if arguments["save"]?.boolValue == true {
            try await vmManager.saveAndStop(stateID: stateID)
            return "VM state \(stateID.uuidString) saved its machine state and stopped "
                + "without resuming, so the save matches the disk; the next start "
                + "restores it instead of booting fresh. The stop was destructive — "
                + "the guest got no shutdown chance."
        }
        switch try await vmManager.stop(stateID: stateID) {
        case .guestShutdown:
            return "VM state \(stateID.uuidString) shut down cleanly."
        case .forced:
            return "VM state \(stateID.uuidString) did not shut down in time and was force-stopped."
        case .stopRequested:
            return "SSH was unavailable for state \(stateID.uuidString); a plain guest shutdown "
                   + "was requested, which may require confirmation inside the guest."
        }
    }

    private func runProvisioningStatus(_ arguments: [String: JSONValue]) throws -> String {
        let states: [VMStateEntity]
        if let value = arguments["state_id"] {
            let stateID = try uuidArgument(value)
            guard let state = library.state(withID: stateID) else {
                throw LibraryError.stateNotFound(stateID)
            }
            states = [state]
        } else {
            states = library.library.states
        }
        return JSONValue.array(states.map(provisioningEntry)).encodedString
    }

    /// One state's provisioning status entry. Derived from the image's guest
    /// version, the persisted record, and whether a proactive run is active —
    /// never triggers provisioning itself.
    private func provisioningEntry(_ state: VMStateEntity) -> JSONValue {
        var entry: [String: JSONValue] = [
            "id": .string(state.id.uuidString),
            "name": .string(state.name),
            "provisioning_active": .bool(vmManager.provisioning.isProvisioning(state.id)),
        ]
        if GuestProvisioningService.reportsNotProvisionable(
                imageVersion: library.image(withID: state.imageID)?.macOSVersion,
                record: state.provisioning) {
            entry["status"] = .string("not-provisionable")
            entry["note"] = .string(
                "The image predates macOS 27 first-boot provisioning: no managed guest account "
                    + "exists yet. Set up the account and Remote Login manually (see ssh_info) — "
                    + "the app probes on every start and provisions automatically once the "
                    + "managed password authenticates.")
            return .object(entry)
        }
        guard let record = state.provisioning else {
            let active = vmManager.provisioning.isProvisioning(state.id)
            entry["status"] = .string(active ? "provisioning" : "pending")
            entry["pending"] = .array(GuestProvisioningSteps.allIDs.map { .string($0) })
            if !active {
                entry["note"] = .string(
                    "No record yet; the steps run automatically the next time the state starts.")
            }
            return .object(entry)
        }
        entry["version"] = .number(Double(record.version))
        entry["completed"] = .array(record.completed.map { .string($0) })
        entry["failed"] = .object(record.failed.mapValues { JSONValue.string($0) })
        let pending = GuestProvisioningSteps.allIDs.filter {
            !record.completed.contains($0) && record.failed[$0] == nil
        }
        entry["pending"] = .array(pending.map { .string($0) })
        if record.version != GuestProvisioningSteps.flavorVersion {
            entry["status"] = .string("stale")
            entry["note"] = .string(
                "Recorded against step-definition version \(record.version); the next start "
                    + "re-runs every step against version \(GuestProvisioningSteps.flavorVersion).")
        } else if record.failed.isEmpty {
            entry["status"] = .string("complete")
        } else {
            entry["status"] = .string("failed")
            entry["hints"] = .array(record.failed.keys.map { id in
                .string("\(id): \(GuestProvisioningSteps.hint(for: id))")
            })
        }
        return .object(entry)
    }

    private func runAttachProject(_ arguments: [String: JSONValue]) async throws -> String {
        let name = try stringArgument(arguments["name"], "name")
        let hostPath = arguments["host_path"]?.stringValue
        let guestPath = try await exchange.attachProject(name: name, hostPath: hostPath)
        return "Attached \u{201C}\(name)\u{201D}. Guest path: \(guestPath)"
    }

    private func runDetachProject(_ arguments: [String: JSONValue]) throws -> String {
        let name = try stringArgument(arguments["name"], "name")
        try exchange.detachProject(name: name)
        return "Detached \u{201C}\(name)\u{201D}."
    }

    private func runListProjects() throws -> String {
        return JSONValue.object([
            "attached": .array(exchange.listProjects().map { JSONValue.string($0) }),
            "uploads": .array(exchange.listUploads().map { JSONValue.string($0) }),
        ]).encodedString
    }

    // MARK: - Instructions

    private func runInstructions() throws -> String {
        try Self.instructionsText(password: library.guestCredentials.password())
    }

    /// The agent-facing usage instructions. Pure so tests can inspect the
    /// composition; the managed password is interpolated by the caller.
    static func instructionsText(password: String) throws -> String {
        return """
        Virtualbench manages macOS virtual machines. A library holds VM \
        images (OS-only base disks) and VM states (runnable environments \
        built on an image with their own CPU, RAM, disks and optional saved \
        state). The menu bar app exposes this MCP server for agents.

        Typical workflow:
        1. list_images / list_states to see what exists.
        2. start_vm with a state_id; pass session_id to claim the state's \
        single agentic session lease. At most two macOS VMs run at once on \
        Apple Silicon.
        3. attach_project to make a host project visible in the guest at \
        /Volumes/vmex/Exchange/Projects/<name> (host_path needs a one-time \
        sandbox grant via the menu bar app: Grant Project Access…). \
        list_projects shows what is attached.
        4. Interact with the running guest: ssh_run for shell commands, \
        ui_elements / ui_press / ui_type for accessibility-driven UI \
        driving (get exact element titles from ui_elements), screenshot \
        for a PNG of the guest screen, vm_ip for the guest address.
        5. provisioning_status reports the guest setup steps (SSH key, \
        sudo, TCC grants) per state; failed steps retry on the next start.
        6. stop_vm to shut down (save=true suspends to disk: the machine \
        state is saved and the VM stops without resuming, so the next start \
        restores the snapshot). \
        debug_recovery_boot boots a state into macOS Recovery for the \
        SIP-off flow.

        Rules:
        - Always run SSH commands in the background if your harness \
        supports background tasks: long commands then leave you free to \
        keep interacting with the guest UI and dismiss any prompts that \
        appear there.
        - ssh_run commands run as root by default (passwordless sudo, \
        self-installed on first use); set elevated=false to run as the \
        user. Pass host to override the resolved guest address.
        - Use read_log (e.g. component=MCP) to debug failed tool calls.

        Root password: the managed agent account \
        (\(GuestCredentialsStore.guestUsername)) uses this password in \
        every state; sudo with it elevates to root:
        \(password)
        """
    }

    // MARK: - Log

    /// Returns the event log as JSON so agents can debug themselves: filter
    /// by level, component and start time; defaults to the last 100 entries.
    private func runReadLog(_ arguments: [String: JSONValue]) throws -> String {
        var level: EventLogService.Level?
        if let raw = arguments["level"]?.stringValue, !raw.isEmpty {
            guard let parsed = EventLogService.Level(rawValue: raw.lowercased()) else {
                throw LibraryError.io("level must be one of: info, warning, error.")
            }
            level = parsed
        }
        let component = arguments["component"]?.stringValue
        var since: Date?
        if let raw = arguments["since"]?.stringValue, !raw.isEmpty {
            guard let date = ISO8601DateFormatter().date(from: raw) else {
                throw LibraryError.io("since must be an ISO 8601 timestamp, "
                                      + "e.g. \(iso(Date())).")
            }
            since = date
        }
        let limit = arguments["limit"]?.intValue ?? 100
        guard limit >= 1 else {
            throw LibraryError.io("limit must be at least 1.")
        }

        let entries = EventLogService.shared
            .entries(level: level, component: component, since: since, limit: limit)
        let payload: [JSONValue] = entries.map { entry in
            var dict: [String: JSONValue] = [
                "timestamp": .string(iso(entry.date)),
                "component": .string(entry.component),
                "level": .string(entry.level.rawValue),
                "message": .string(entry.message),
            ]
            if let stateID = entry.stateID {
                dict["state_id"] = .string(stateID.uuidString)
            }
            return .object(dict)
        }
        return JSONValue.array(payload).encodedString
    }

    // MARK: - SSH

    private func runSSHRun(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        let command = try stringArgument(arguments["command"], "command")
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard vmManager.runState(for: stateID).isActive else {
            throw LibraryError.stateBusy(stateID, reason: "the VM is not running; call start_vm first")
        }
        let user = arguments["user"]?.stringValue ?? GuestCredentialsStore.guestUsername
        let password = arguments["password"]?.stringValue
        let elevated = arguments["elevated"]?.boolValue ?? true
        let host = arguments["host"]?.stringValue
        let timeout = arguments["timeout_seconds"]?.intValue ?? GuestSSH.defaultTimeoutSeconds
        let managedPassword = try? library.guestCredentials.password()
        let keys = try sshKeys.ensureKeyMaterial(password: password ?? managedPassword)
        let result = try await GuestSSH.runElevatedCommand(state: state,
                                                     user: user,
                                                     command: command,
                                                     host: host,
                                                     password: password ?? managedPassword,
                                                     elevated: elevated,
                                                     managedPassword: managedPassword,
                                                     timeoutSeconds: timeout,
                                                     keys: keys)
        return JSONValue.object([
            "exit_code": .number(Double(result.exitCode)),
            "stdout": .string(result.stdout),
            "stderr": .string(result.stderr),
        ]).encodedString
    }

    private func runSSHInfo(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        let running = vmManager.runState(for: stateID).isActive
        let mac = VMConfigurationBuilder.guestMACAddressString(for: state)
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        var address: String?
        var addressErrorDescription: String?
        do {
            address = try await GuestSSH.resolveGuestAddress(for: state, keys: keys)
        } catch {
            addressErrorDescription = (error as? GuestSSHError)?.errorDescription
                ?? error.localizedDescription
        }
        let publicKey = try sshKeys.publicKeyBody()

        var entry: [String: JSONValue] = [
            "state_id": .string(stateID.uuidString),
            "state_name": .string(state.name),
            "running": .bool(running),
            "guest_mac": .string(mac),
            "guest_ip": address.map { .string($0) } ?? .null,
            "user_hint": .string(GuestCredentialsStore.guestUsername),
            "public_key_path": .string(library.baseDirectory
                .appendingPathComponent("SSH/\(SSHKeyStore.keyName).pub").path),
            "public_key": .string(publicKey),
            "bootstrap": .string(
                "States installed from a macOS 27+ image need no setup: the first boot "
                + "provisions the managed agent account (user \(GuestCredentialsStore.guestUsername), "
                + "the app's managed password, Remote Login enabled, automatic login), and "
                + "ssh_run elevates via passwordless sudo it installs itself. For older "
                + "images, enable Remote Login in the guest (System Settings → General → "
                + "Sharing) and create or reuse an account; ssh_run then authenticates with "
                + "the managed password via askpass. The app probes on every start and runs "
                + "the post-setup steps automatically once the managed password authenticates."),
        ]
        if address == nil {
            entry["guest_ip_hint"] = .string(addressErrorDescription
                ?? "No DHCP lease or reachable guest found yet for this MAC. Wait for the "
                   + "guest to finish booting and retry, or read the IP inside the guest "
                   + "and pass host=<IP> to ssh_run.")
        }
        return JSONValue.object(entry).encodedString
    }

    // MARK: - Guest IP

    /// Resolves a running state's guest IP: the DHCP lease keyed by the
    /// state's MAC, with the NAT-subnet probe as fallback. The agent never
    /// needs a host-side command or an in-guest lookup.
    private func runVMIP(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard vmManager.runState(for: stateID).isActive else {
            throw LibraryError.stateBusy(stateID, reason: "the VM is not running; call start_vm first")
        }
        let mac = VMConfigurationBuilder.guestMACAddressString(for: state)
        if let leased = try? GuestSSH.leaseIPAddress(for: state) {
            return Self.vmIPEntry(stateID: stateID, name: state.name, mac: mac,
                                  address: leased, source: "dhcp-lease")
        }
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        do {
            let probed = try await GuestSSH.probeGuestAddress(keys: keys)
            return Self.vmIPEntry(stateID: stateID, name: state.name, mac: mac,
                                  address: probed, source: "nat-probe")
        } catch {
            throw LibraryError.io(
                "No guest IP found yet for state \(state.name) (MAC \(mac)): "
                    + "no DHCP lease and no attributable guest on the NAT subnet. "
                    + "The guest may still be booting — retry in a moment.")
        }
    }

    private static func vmIPEntry(stateID: UUID, name: String, mac: String,
                                  address: String, source: String) -> String {
        JSONValue.object([
            "state_id": .string(stateID.uuidString),
            "state_name": .string(name),
            "guest_mac": .string(mac),
            "guest_ip": .string(address),
            "source": .string(source),
        ]).encodedString
    }

    // MARK: - Screenshot

    /// Captures the guest's screen in the guest: `screencapture` runs over
    /// SSH on key auth and writes the PNG through the Exchange share, where
    /// the host reads it back. Requires the tcc-capture post-setup step,
    /// which bakes the Screen Recording grant SSH sessions need — and that
    /// step needs SIP disabled in the state (see debug_recovery_boot).
    private func runScreenshot(_ arguments: [String: JSONValue]) async throws -> [JSONValue] {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard vmManager.runState(for: stateID).isActive else {
            throw LibraryError.stateBusy(stateID, reason: "the VM is not running; call start_vm first")
        }
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        let host: String
        if let override = arguments["host"]?.stringValue, !override.isEmpty {
            host = override
        } else {
            host = try await GuestSSH.resolveGuestAddress(for: state, keys: keys)
        }
        let timeout = arguments["timeout_seconds"]?.intValue ?? GuestSSH.defaultTimeoutSeconds
        let relativePath = "Screenshots/\(stateID.uuidString).png"
        let result = try await GuestSSH.runCommand(
            state: state,
            user: GuestCredentialsStore.guestUsername,
            command: Self.screencaptureCommand(relativePath: relativePath),
            host: host,
            password: nil,
            timeoutSeconds: timeout,
            keys: keys)
        guard result.exitCode == 0 else {
            throw LibraryError.io(
                "The in-guest screencapture failed with exit code \(result.exitCode): "
                    + result.stderr)
        }
        let pngURL = library.exchangeDirectory().appendingPathComponent(relativePath)
        let png: Data
        if let exchanged = await waitForPNG(at: pngURL) {
            png = exchanged
            try? FileManager.default.removeItem(at: pngURL)
        } else {
            // The Exchange share is not mounted in this guest (measured live:
            // some macOS guests never see the virtiofs device), so read the
            // frame back over the SSH channel instead.
            EventLogService.shared.log(
                "MCP",
                "The Exchange share is not mounted in the guest; the PNG is being "
                    + "read back over SSH",
                level: .warning, stateID: stateID)
            let fallbackPath = "/tmp/vmcp-screenshots/\(stateID.uuidString).png"
            let quoted = GuestSSH.shellQuote(fallbackPath)
            let readBack = try await GuestSSH.runCommand(
                state: state,
                user: GuestCredentialsStore.guestUsername,
                command: "base64 -i \(quoted) && rm -f \(quoted)",
                host: host,
                password: nil,
                timeoutSeconds: timeout,
                keys: keys,
                outputLimit: 16_000_000)
            let payload = readBack.stdout.filter { !$0.isNewline && !$0.isWhitespace }
            guard !payload.isEmpty, let decoded = Data(base64Encoded: payload) else {
                throw LibraryError.io("The captured PNG could not be read back from "
                    + "the guest: \(readBack.stderr)")
            }
            png = decoded
        }
        guard png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else {
            throw LibraryError.io("The captured file is not a valid PNG.")
        }
        return [
            .object([
                "type": .string("image"),
                "mimeType": .string("image/png"),
                "data": .string(png.base64EncodedString()),
            ]),
            .object([
                "type": .string("text"),
                "text": .string("PNG, \(png.count) bytes, captured in the guest "
                                + "with screencapture over SSH."),
            ]),
        ]
    }

    /// Pure for tests: the in-guest capture command. `caffeinate -u` wakes
    /// the display so the frame is not a sleep-dimmed one. The Exchange
    /// share is the preferred destination (zero-copy read-back on the
    /// host side); guests that never mounted the virtiofs share fall back
    /// to a /tmp directory that the host reads over SSH.
    static func screencaptureCommand(relativePath: String) -> String {
        let fileName = (relativePath as NSString).lastPathComponent
        let exchangeRoot = String(ProjectExchangeService.guestPath(for: "").dropLast())
        return "d='\(ProjectExchangeService.guestPath(for: "Screenshots"))'; "
            + "[ -d '\(exchangeRoot)' ] || d='/tmp/vmcp-screenshots'; "
            + "mkdir -p \"$d\"; caffeinate -u -t 2; "
            + "screencapture -x \"$d/\(fileName)\""
    }

    /// Polls briefly for the guest-written PNG to appear on the host side
    /// of the Exchange share; virtiofs writes are normally visible by the
    /// time the SSH command has returned. Nil when the share path never
    /// materialized.
    private func waitForPNG(at url: URL) async -> Data? {
        let deadline = Date().addingTimeInterval(10)
        while true {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                return data
            }
            guard Date() < deadline else { return nil }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    // MARK: - Guest UI driving

    /// Runs one guest AX helper invocation as the guest user (never root —
    /// the TCC grants are baked for the sshd attribution identities). The
    /// helper binary is pushed from the app bundle into the guest's /tmp on
    /// the same SSH round trip.
    private func runUIHelper(_ arguments: [String: JSONValue],
                             invocation: () -> String) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard vmManager.runState(for: stateID).isActive else {
            throw LibraryError.stateBusy(stateID, reason: "the VM is not running; call start_vm first")
        }
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        let host: String
        if let override = arguments["host"]?.stringValue, !override.isEmpty {
            host = override
        } else {
            host = try await GuestSSH.resolveGuestAddress(for: state, keys: keys)
        }
        guard let base64 = GuestAXCommands.helperBase64() else {
            throw LibraryError.io("\(GuestAXCommands.helperName) is not embedded in "
                + "the app bundle; rebuild the app.")
        }
        let command = GuestAXCommands.command(base64: base64, invocation())
        let result = try await GuestSSH.runElevatedCommand(
            state: state,
            user: GuestCredentialsStore.guestUsername,
            command: command,
            host: host,
            password: nil,
            elevated: false,
            managedPassword: nil,
            timeoutSeconds: 30,
            keys: keys)
        guard result.exitCode == 0 else {
            throw LibraryError.io(Self.axFailureDescription(exitCode: result.exitCode,
                                                           stderr: result.stderr))
        }
        return result.stdout
    }

    /// Turns a helper failure into an agent-facing message: process/element
    /// misses carry the helper's own listing, and an AX -25204 routes the
    /// agent to provisioning_status for the Accessibility grant.
    static func axFailureDescription(exitCode: Int32, stderr: String) -> String {
        var text: String
        switch exitCode {
        case 3:
            text = "process not found in the guest: " + stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        case 4:
            text = "element not found; the helper listed what is available:\n" + stderr
        default:
            text = "The guest UI helper failed with exit code \(exitCode): \(stderr)"
        }
        if stderr.contains("-25204") {
            text += "\n(hint: \(GuestProvisioningSteps.hint(for: "tcc-automation")))"
        }
        return text
    }

    private func runUIElements(_ arguments: [String: JSONValue]) async throws -> String {
        let process = try stringArgument(arguments["process"], "process")
        return try await runUIHelper(arguments) {
            GuestAXCommands.uiElementsCommand(process: process)
        }
    }

    private func runUIPress(_ arguments: [String: JSONValue]) async throws -> String {
        let process = try stringArgument(arguments["process"], "process")
        let title = try stringArgument(arguments["title"], "title")
        let role = arguments["role"]?.stringValue ?? "AXButton"
        let mode = arguments["mode"]?.stringValue ?? "ax"
        guard mode == "ax" || mode == "click" else {
            throw LibraryError.io("mode must be \"ax\" or \"click\".")
        }
        let outcome = try await runUIHelper(arguments) {
            GuestAXCommands.uiPressCommand(process: process, role: role,
                                           title: title, mode: mode)
        }
        EventLogService.shared.log("MCP",
                            "ui_press: \(process) \(role) '\(title)' mode=\(mode): \(outcome.trimmingCharacters(in: .whitespacesAndNewlines))",
                            stateID: try uuidArgument(arguments["state_id"]))
        return outcome
    }

    private func runUIType(_ arguments: [String: JSONValue]) async throws -> String {
        let process = try stringArgument(arguments["process"], "process")
        let text = try stringArgument(arguments["text"], "text")
        let outcome = try await runUIHelper(arguments) {
            GuestAXCommands.uiTypeCommand(process: process, text: text)
        }
        EventLogService.shared.log("MCP",
                            "ui_type: \(process): \(outcome.trimmingCharacters(in: .whitespacesAndNewlines))",
                            stateID: try uuidArgument(arguments["state_id"]))
        return outcome
    }

    // MARK: - Recovery boot

    /// Completes a pending base-storage growth for a stopped state: boots a
    /// helper VM with the target's stacked boot disk attached as a secondary
    /// device, relocates the trailing Apple_APFS_Recovery partition to the
    /// end of the disk, and grows the APFS container into the freed space.
    /// The target's own VM cannot do this (its boot disk refuses raw writes
    /// while mounted, and diskutil cannot move partitions) — from the helper
    /// the disk is a plain secondary device and everything is standard
    /// diskutil/gpt. Writes land in the target's overlay layer, leaving the
    /// shared base image untouched.
    private func runCompleteGrowth(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let target = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        guard !vmManager.runState(for: stateID).isActive else {
            throw LibraryError.stateBusy(stateID, reason: "the state to resize is running")
        }
        guard target.baseStorageSizeBytes != nil else {
            throw LibraryError.io("State \u{201C}\(target.name)\u{201D} has no base-storage "
                                  + "resize recorded; set one with edit_state (base_storage_gib) first.")
        }
        let helperID: UUID
        if let explicit = arguments["helper_state_id"]?.stringValue {
            guard let uuid = UUID(uuidString: explicit) else {
                throw LibraryError.io("helper_state_id must be a valid UUID (see list_states).")
            }
            helperID = uuid
        } else if let candidate = library.library.states.first(where: {
            $0.id != stateID && !vmManager.runState(for: $0.id).isActive && $0.extraDisks.isEmpty
        }) {
            helperID = candidate.id
        } else {
            throw LibraryError.io("No stopped state without extra disks is available as the "
                                  + "resize helper; stop another state and pass helper_state_id.")
        }
        guard helperID != stateID else {
            throw LibraryError.stateBusy(stateID, reason: "the helper cannot be the state being resized")
        }
        guard let helper = library.state(withID: helperID) else {
            throw LibraryError.stateNotFound(helperID)
        }
        guard !vmManager.runState(for: helperID).isActive else {
            throw LibraryError.stateBusy(helperID, reason: "the helper state is already running")
        }
        guard helper.extraDisks.isEmpty else {
            throw LibraryError.stateBusy(helperID, reason: "the helper state has extra "
                + "disks; the attached boot disk must be the only external one")
        }

        try await vmManager.start(stateID: helperID, attachStateDisk: stateID)
        do {
            try await waitForHelperSSH(helper)
            let targetDisk = try await findAttachedDisk(helper)
            let showDisk = try await helperCommand(helper, "gpt show \(targetDisk)")
            guard BaseStorageSurgery.hasPendingGrowth(showDisk.stdout) else {
                try await vmManager.forceStop(stateID: helperID)
                return "State \u{201C}\(target.name)\u{201D} has no pending growth on its "
                    + "boot disk; nothing was changed. Attached disk report: "
                    + (showDisk.stdout.isEmpty
                        ? "empty (exit \(showDisk.exitCode), "
                          + (showDisk.stderr.isEmpty ? "no stderr" : "stderr: " + showDisk.stderr) + ")"
                        : showDisk.stdout)
            }
            guard let plan = BaseStorageSurgery.plan(fromGPTShow: showDisk.stdout) else {
                try await vmManager.forceStop(stateID: helperID)
                throw LibraryError.io("The boot disk layout is not the expected GPT + APFS "
                                      + "+ recovery shape; no changes were made. gpt output:\n"
                                      + showDisk.stdout + showDisk.stderr)
            }
            let result = try await helperCommand(
                helper, BaseStorageSurgery.relocationScript(plan: plan, disk: targetDisk))
            guard result.exitCode == 0 else {
                let diagnostics = try? await helperCommand(helper, """
                    diskutil unmountDisk force /dev/\(targetDisk)
                    echo ---MOUNT---
                    mount
                    echo ---OPEN---
                    lsof /dev/\(targetDisk) 2>/dev/null | head -8
                    echo ---WRITE-PROBE---
                    dd if=/dev/zero of=/dev/\(targetDisk) bs=512 seek=150000000 count=1 2>&1
                    echo ---GPT-PROBE---
                    gpt show /dev/\(targetDisk) 2>&1 | head -3
                    """)
                try await vmManager.forceStop(stateID: helperID)
                throw LibraryError.io("The resize surgery failed: "
                                      + (result.stderr.isEmpty
                                          ? "exit \(result.exitCode)" : result.stderr)
                                      + "\n\nHelper state: \(diagnostics.map { $0.stdout + $0.stderr } ?? "unavailable")")
            }
            _ = try? await helperCommand(helper,
                                         "diskutil unmountDisk force /dev/\(targetDisk)")
            let after = try await helperCommand(helper, "gpt show \(targetDisk)")
            guard let afterPlan = BaseStorageSurgery.plan(fromGPTShow: after.stdout),
                  afterPlan.recoveryIndex != plan.recoveryIndex,
                  !BaseStorageSurgery.hasPendingGrowth(after.stdout) else {
                throw LibraryError.io("The partition map does not show the expected result "
                                      + "after the resize; inspect the guest before rebooting.")
            }
            try await vmManager.forceStop(stateID: helperID)
            EventLogService.shared.log("MCP",
                                "Base storage growth completed for state \(stateID): recovery "
                                    + "partition relocated to sector \(afterPlan.newStartSector), "
                                    + "APFS container expanded",
                                stateID: stateID)
            return "State \u{201C}\(target.name)\u{201D}: the recovery partition was relocated "
                + "to the end of the boot disk and the APFS container now fills the grown "
                + "device. Recovery boots keep working. The next start sees the full capacity."
        } catch {
            try? await vmManager.forceStop(stateID: helperID)
            throw error
        }
    }

    /// Locates the attached boot disk in the helper guest: the external disk
    /// (USB) whose partition map has a pending growth. Hardcoding a device
    /// number does not work — macOS numbers external USB disks unpredictably
    /// (observed disk6 with the helper's own iSC/container/recovery at
    /// disk1–disk3). Each candidate is force-unmounted first: the helper's
    /// macOS auto-mounts the foreign container, and whole-disk raw access
    /// needs those volumes gone.
    private func findAttachedDisk(_ helper: VMStateEntity) async throws -> String {
        let listing = try await helperCommand(helper, "diskutil list")
        let candidates = BaseStorageSurgery.externalDisks(fromDiskutilList: listing.stdout)
        guard !candidates.isEmpty else {
            throw LibraryError.io("No external disk is visible in the helper guest; the "
                                  + "state's boot disk did not attach.")
        }
        for candidate in candidates {
            _ = try? await helperCommand(helper,
                                         "diskutil unmountDisk force /dev/\(candidate)")
            let show = try await helperCommand(helper, "gpt show \(candidate)")
            if BaseStorageSurgery.hasPendingGrowth(show.stdout) {
                return candidate
            }
        }
        throw LibraryError.io("None of the helper's external disks "
                              + "(\(candidates.joined(separator: ", "))) has a pending "
                              + "base-storage growth.")
    }

    /// Polls the helper guest's SSH until it answers (macOS boot plus first
    /// provisioning can take minutes).
    private func waitForHelperSSH(_ helper: VMStateEntity) async throws {
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        let managedPassword = try? library.guestCredentials.password()
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            do {
                let result = try await GuestSSH.runElevatedCommand(
                    state: helper, user: GuestCredentialsStore.guestUsername,
                    command: "true", host: nil, password: nil, elevated: false,
                    managedPassword: managedPassword, timeoutSeconds: 15, keys: keys)
                if result.exitCode == 0 { return }
            } catch {}
            try await Task.sleep(for: .seconds(5))
        }
        throw LibraryError.io("The resize helper's guest SSH did not become reachable "
                              + "within 5 minutes.")
    }

    private func helperCommand(_ helper: VMStateEntity,
                               _ command: String) async throws -> GuestSSHResult {
        let keys = try sshKeys.ensureKeyMaterial(password: nil)
        let managedPassword = try? library.guestCredentials.password()
        return try await GuestSSH.runElevatedCommand(
            state: helper, user: GuestCredentialsStore.guestUsername,
            command: command, host: nil, password: nil, elevated: true,
            managedPassword: managedPassword, timeoutSeconds: 600, keys: keys)
    }

    // MARK: - Recovery boot

    /// Boots a stopped state into macOS Recovery — the temporary debug
    /// affordance for the SIP-off flow. A human then types `csrutil
    /// disable` with the managed credentials into the recovery Terminal
    /// through the state's display window; the boot-policy change lands in
    /// the state's overlay, and the tcc-capture step succeeds on the next
    /// normal start. No provisioning runs for a recovery boot.
    private func runDebugRecoveryBoot(_ arguments: [String: JSONValue]) async throws -> String {
        let stateID = try uuidArgument(arguments["state_id"])
        guard let state = library.state(withID: stateID) else {
            throw LibraryError.stateNotFound(stateID)
        }
        try await vmManager.start(stateID: stateID, recoveryBoot: true)
        return "State \u{201C}\(state.name)\u{201D} is booting into macOS Recovery. Open its "
            + "display window, run `csrutil disable` in the recovery Terminal with the "
            + "managed \(GuestCredentialsStore.guestUsername) credentials, then reboot "
            + "the guest so the change lands in the state's overlay. Post-setup steps "
            + "were skipped for this boot; the next normal start re-runs them."
    }

    // MARK: - Argument helpers

    private func stringArgument(_ value: JSONValue?, _ name: String) throws -> String {
        guard let value = value?.stringValue, !value.isEmpty else {
            throw LibraryError.io("Missing required string argument: \(name)")
        }
        return value
    }

    private func uuidArgument(_ value: JSONValue?) throws -> UUID {
        guard let string = value?.stringValue, let uuid = UUID(uuidString: string) else {
            throw LibraryError.io("state_id must be a valid UUID (see list_states).")
        }
        return uuid
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }
}

/// Tool descriptors shared by tools/list and dispatch.
enum MCPTool {
    /// Explicit list: protocol-derived `allCases` synthesis is unreliable under
    /// MainActor default isolation.
    static var all: [MCPTool] {
        [.listImages, .listStates, .createState, .editState, .completeGrowth,
         .duplicateState, .deleteState,
         .startVM, .stopVM,
         .attachProject, .detachProject, .listProjects,
         .sshRun, .sshInfo, .vmIP, .screenshot, .readLog, .provisioningStatus,
         .debugRecoveryBoot, .uiElements, .uiPress, .uiType, .instructions]
    }

    case listImages
    case listStates
    case createState
    case editState
    case completeGrowth
    case duplicateState
    case deleteState
    case startVM
    case stopVM
    case attachProject
    case detachProject
    case listProjects
    case sshRun
    case sshInfo
    case vmIP
    case screenshot
    case readLog
    case provisioningStatus
    case debugRecoveryBoot
    case uiElements
    case uiPress
    case uiType
    case instructions

    var name: String {
        switch self {
        case .listImages: return "list_images"
        case .listStates: return "list_states"
        case .createState: return "create_state"
        case .editState: return "edit_state"
        case .completeGrowth: return "complete_base_storage_growth"
        case .duplicateState: return "duplicate_state"
        case .deleteState: return "delete_state"
        case .startVM: return "start_vm"
        case .stopVM: return "stop_vm"
        case .attachProject: return "attach_project"
        case .detachProject: return "detach_project"
        case .listProjects: return "list_projects"
        case .sshRun: return "ssh_run"
        case .sshInfo: return "ssh_info"
        case .vmIP: return "vm_ip"
        case .screenshot: return "screenshot"
        case .readLog: return "read_log"
        case .provisioningStatus: return "provisioning_status"
        case .debugRecoveryBoot: return "debug_recovery_boot"
        case .uiElements: return "ui_elements"
        case .uiPress: return "ui_press"
        case .uiType: return "ui_type"
        case .instructions: return "instructions"
        }
    }

    var description: String {
        switch self {
        case .listImages:
            return "List VM images (OS-only base disks) available in the library."
        case .listStates:
            return "List VM states (runnable environments) with their IDs and status."
        case .createState:
            return "Create a new VM state (runnable environment) from a VM image: give image_id "
                   + "(from list_images) and a name. cpu_count (default 4) and memory_gib "
                   + "(default 8) are optional. The state starts empty (fresh guest); the "
                   + "overlay is created on first start. Returns the new state's JSON."
        case .editState:
            return "Edit a VM state: rename it (name), set its notes, or adjust its base "
                   + "storage (base_storage_gib — grow-only, only while the VM is stopped; "
                   + "the grown space is stranded behind the recovery partition until "
                   + "complete_base_storage_growth runs). Returns the updated state's JSON."
        case .completeGrowth:
            return "Complete a pending base-storage growth for a stopped VM state: boots a "
                   + "helper VM with the state's boot disk attached as a secondary device, "
                   + "relocates the trailing Apple_APFS_Recovery partition to the end of the "
                   + "disk (recovery boots keep working — the partition is moved, not erased), "
                   + "and grows the APFS container into the freed space. Pass state_id; "
                   + "helper_state_id optionally names the helper (default: any other stopped "
                   + "state without extra disks). The state must have a resize recorded via "
                   + "edit_state base_storage_gib. The helper is force-stopped afterwards."
        case .duplicateState:
            return "Duplicate a VM state as a full clone for safekeeping: the copy keeps the "
                   + "source's disk contents (everything the guest wrote), machine identity, "
                   + "extra disks, and saved machine state, under a new ID. Pass name to "
                   + "rename the copy (default \"<source name> copy\"). The source must not "
                   + "be running. Returns the copy's JSON."
        case .deleteState:
            return "Delete a VM state and all of its artifacts. The state must not be running."
        case .startVM:
            return "Start a VM state. Optionally claim its single agentic session lease with session_id."
        case .stopVM:
            return "Stop a VM state without the guest's shutdown confirmation dialog: the guest "
                   + "is asked over SSH to shut down now, with a destructive force stop as "
                   + "fallback when it does not finish. Guests without SSH access get a plain "
                   + "stop request, which may prompt for confirmation inside the guest. Set "
                   + "save=true to suspend to disk instead: the machine state is saved and the "
                   + "VM stops immediately without resuming (destructive), so the save matches "
                   + "the disk exactly and the next start restores it."
        case .attachProject:
            return "Attach a project to the shared directory via symlink: a host directory path (host_path) is first cloned copy-on-write into Exchange/Uploads so the guest can follow the attachment, or a project already in Exchange/Uploads (e.g. from an earlier attachment) is attached directly. host_path needs a one-time sandbox grant: open the menu bar app, choose Grant Project Access…, and pick the folder or an ancestor (e.g. ~/Developer). Guests see it at /Volumes/vmex/Exchange/Projects/<name>."
        case .detachProject:
            return "Remove a project attachment from the shared directory."
        case .listProjects:
            return "List attached projects and uploaded projects."
        case .sshRun:
            return "Run a shell command inside a running VM state's guest over SSH and get its exit code plus stdout/stderr. Commands run as root by default (passwordless sudo, self-installed on first use); set elevated=false to run as the user. Authenticates with the app's managed key or managed password; the guest's IP is resolved automatically; pass host to override."
        case .sshInfo:
            return "SSH connection details for a VM state: guest IP (DHCP lease, NAT-subnet probe fallback), MAC address, managed agent credentials, the app's public key, and what (if anything) still needs manual setup in the guest."
        case .vmIP:
            return "Get a running VM state's guest IP address given its state ID: resolved from the system DHCP lease keyed by the state's MAC address, with a NAT-subnet probe as fallback. No host-side commands or in-guest lookups are needed."
        case .screenshot:
            return "Capture a screenshot of a running VM state's guest desktop by running the guest's own screencapture over SSH (key auth) and reading the PNG back through the Exchange share; the PNG comes back as image content. Requires the tcc-capture post-setup step, which bakes the Screen Recording grants SSH sessions need and needs SIP disabled in the state — see provisioning_status and debug_recovery_boot when the capture fails."
        case .readLog:
            return "Read the app's event log: VM lifecycle events (starts, boots, restores, saves, stops, delegate transitions), session leases, and every MCP tool call with its outcome, plus errors. Use it to debug what actually happened after a failed call. Filters: level (info/warning/error), component (e.g. Virtualization, MCP, Library, MCP Server), since (ISO 8601 timestamp), limit (default 100). Entries are returned oldest first as JSON with ISO timestamps; passwords and archives are redacted."
        case .provisioningStatus:
            return "Post-setup provisioning status for VM states: which guest setup steps (managed SSH key, passwordless sudo, TCC capture grants, Screen Sharing enable, session hygiene) are completed, failed with reasons and hints, or pending. Pass state_id for one state; omit it for all states. Steps run automatically right after a state starts — this tool never triggers them; a failed step is retried on the next start."
        case .debugRecoveryBoot:
            return "Temporary debug affordance for the SIP-off flow: boot a stopped VM state into macOS Recovery so SIP can be disabled for that state. Open the state's display window, run `csrutil disable` in the recovery Terminal with the managed agent credentials, then reboot the guest — the boot-policy change lands in the state's overlay and the tcc-capture step (which the screenshot tool needs) succeeds on the next normal start. No provisioning runs for a recovery boot."
        case .uiElements:
            return "Dump a running VM state guest app's accessibility (AX) tree as a JSON array of elements: role, title, value, position, size, available actions. Read exact button titles from this dump before calling ui_press — press matching is role+exact-title. Requires post-setup provisioning complete (Accessibility + PostEvent TCC grants; see provisioning_status). Verify presses with this tool again (element values) or with screenshot."
        case .uiPress:
            return "Press a button (or any AX element) in a running VM state guest app by role + exact title — get exact titles from ui_elements. Default path is the AX press action; mode=\"click\" forces the CGEventPostToPid click at the element's center (the tool response says which path ran). Requires post-setup provisioning complete (see provisioning_status); a -25204 error means the Accessibility grant is missing."
        case .uiType:
            return "Type text into a running VM state guest app as focus-independent keystrokes via CGEventPostToPid (printable ASCII, tab, return). Verify the result with ui_elements (text values) or screenshot. Requires post-setup provisioning complete (see provisioning_status)."
        case .instructions:
            return "General instructions for using this virtualization app: the typical workflow (list, start, attach projects, interact over SSH and UI tools, stop), operating rules — including running SSH commands in the background so the guest UI stays interactive — and the managed root password. Call this once at the start of a session."
        }
    }

    var inputSchema: JSONValue {
        var properties: [String: JSONValue] = [:]
        var required: [JSONValue] = []

        switch self {
        case .listImages, .listStates, .listProjects:
            break
        case .createState:
            properties["image_id"] = .object(["type": .string("string")])
            properties["name"] = .object(["type": .string("string")])
            properties["cpu_count"] = .object(["type": .string("number"),
                                               "description": .string("vCPU count (default 4).")])
            properties["memory_gib"] = .object(["type": .string("number"),
                                                "description": .string("Memory in GiB (default 8).")])
            required = [.string("image_id"), .string("name")]
        case .editState:
            properties["state_id"] = .object(["type": .string("string")])
            properties["name"] = .object(["type": .string("string"),
                                          "description": .string("New name.")])
            properties["notes"] = .object(["type": .string("string"),
                                           "description": .string("New notes text.")])
            properties["base_storage_gib"] = .object(["type": .string("number"),
                                                      "description": .string("Boot disk capacity in GiB (grow-only; VM must be stopped).")])
            required = [.string("state_id")]
        case .completeGrowth:
            properties["state_id"] = .object(["type": .string("string")])
            properties["helper_state_id"] = .object(["type": .string("string"),
                                                     "description": .string("State to run the resize from (default: any other stopped state without extra disks).")])
            required = [.string("state_id")]
        case .duplicateState:
            properties["state_id"] = .object(["type": .string("string")])
            properties["name"] = .object(["type": .string("string"),
                                          "description": .string("Name for the copy (default \"<source name> copy\").")])
            required = [.string("state_id")]
        case .deleteState:
            properties["state_id"] = .object(["type": .string("string")])
            required = [.string("state_id")]
        case .startVM:
            properties["state_id"] = .object(["type": .string("string")])
            properties["session_id"] = .object(["type": .string("string")])
            required = [.string("state_id")]
        case .stopVM:
            properties["state_id"] = .object(["type": .string("string")])
            properties["save"] = .object(["type": .string("boolean")])
            required = [.string("state_id")]
        case .attachProject:
            properties["name"] = .object(["type": .string("string")])
            properties["host_path"] = .object(["type": .string("string")])
            required = [.string("name")]
        case .detachProject:
            properties["name"] = .object(["type": .string("string")])
            required = [.string("name")]
        case .sshRun:
            properties["state_id"] = .object(["type": .string("string")])
            properties["command"] = .object(["type": .string("string")])
            properties["user"] = .object(["type": .string("string")])
            properties["elevated"] = .object(["type": .string("boolean"),
                                              "description": .string("Run the command as root via sudo (default true).")])
            properties["password"] = .object(["type": .string("string"),
                                              "description": .string("SSH password override; the app's managed guest password is used when omitted.")])
            properties["host"] = .object(["type": .string("string"),
                                          "description": .string("Guest IP or hostname override; resolved from the DHCP lease when omitted.")])
            properties["timeout_seconds"] = .object(["type": .string("number")])
            required = [.string("state_id"), .string("command")]
        case .sshInfo:
            properties["state_id"] = .object(["type": .string("string")])
            required = [.string("state_id")]
        case .vmIP:
            properties["state_id"] = .object(["type": .string("string")])
            required = [.string("state_id")]
        case .screenshot:
            properties["state_id"] = .object(["type": .string("string")])
            properties["host"] = .object(["type": .string("string"),
                                           "description": .string("Guest IP or hostname override; resolved from the DHCP lease when omitted.")])
            properties["timeout_seconds"] = .object(["type": .string("number")])
            required = [.string("state_id")]
        case .readLog:
            properties["level"] = .object(["type": .string("string"),
                                           "enum": .array([.string("info"), .string("warning"), .string("error")]),
                                           "description": .string("Only entries with this level.")])
            properties["component"] = .object(["type": .string("string"),
                                               "description": .string("Only entries from this component (e.g. Virtualization, MCP, Library, MCP Server).")])
            properties["since"] = .object(["type": .string("string"),
                                           "description": .string("Only entries at or after this ISO 8601 timestamp.")])
            properties["limit"] = .object(["type": .string("number"),
                                           "description": .string("Return at most the last this many matching entries (default 100).")])
        case .provisioningStatus:
            properties["state_id"] = .object(["type": .string("string"),
                                              "description": .string("One state's status; all states when omitted.")])
        case .debugRecoveryBoot:
            properties["state_id"] = .object(["type": .string("string")])
            required = [.string("state_id")]
        case .uiElements:
            properties["state_id"] = .object(["type": .string("string")])
            properties["process"] = .object(["type": .string("string"),
                                             "description": .string("Process name to resolve via pgrep -f (e.g. Calculator).")])
            properties["host"] = .object(["type": .string("string"),
                                          "description": .string("Guest IP or hostname override; resolved from the DHCP lease when omitted.")])
            required = [.string("state_id"), .string("process")]
        case .uiPress:
            properties["state_id"] = .object(["type": .string("string")])
            properties["process"] = .object(["type": .string("string"),
                                             "description": .string("Process name to resolve via pgrep -f (e.g. Calculator).")])
            properties["title"] = .object(["type": .string("string"),
                                           "description": .string("Exact element title, case-sensitive, from ui_elements.")])
            properties["role"] = .object(["type": .string("string"),
                                          "description": .string("AX role to match (default AXButton).")])
            properties["mode"] = .object(["type": .string("string"),
                                          "enum": .array([.string("ax"), .string("click")]),
                                          "description": .string("ax (default) tries the AX press action first and falls back to a click; click forces the CGEventPostToPid click.")])
            properties["host"] = .object(["type": .string("string"),
                                          "description": .string("Guest IP or hostname override; resolved from the DHCP lease when omitted.")])
            required = [.string("state_id"), .string("process"), .string("title")]
        case .uiType:
            properties["state_id"] = .object(["type": .string("string")])
            properties["process"] = .object(["type": .string("string"),
                                             "description": .string("Process name to resolve via pgrep -f (e.g. TextEdit).")])
            properties["text"] = .object(["type": .string("string"),
                                          "description": .string("Text to type (printable ASCII, \\t, \\r).")])
            properties["host"] = .object(["type": .string("string"),
                                          "description": .string("Guest IP or hostname override; resolved from the DHCP lease when omitted.")])
            required = [.string("state_id"), .string("process"), .string("text")]
        case .instructions:
            break
        }

        var schema: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            schema["required"] = .array(required)
        }
        return .object(schema)
    }
}
