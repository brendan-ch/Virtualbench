import Combine
import Observation
import SwiftUI

struct MenuBarContentView: View {
    @State private var model: ViewModel
    private let grants: GrantedAccessStore
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    init(library: LibraryStore, vmManager: VMManagerService, server: MCPServerService,
         grants: GrantedAccessStore) {
        self.grants = grants
        _model = State(wrappedValue: ViewModel(library: library, vmManager: vmManager,
                                               server: server))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Divider()
            if model.states.isEmpty {
                Text("No VM states yet.")
                    .foregroundStyle(.secondary)
            } else {
                states
            }
            Divider()
            GrantedAccessSectionView(grants: grants)
            Divider()
            footer
        }
        .padding(8)
        .frame(width: 280)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.isRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(model.serverStatusText)
                Spacer()
            }
            HStack {
                Button("Manage VMs…") {
                    openWindow(id: "manager")
                    NSApp.activate()
                }
                .keyboardShortcut("o")
                Button("Settings…") {
                    NSApp.activate()
                    openSettings()
                }
                .keyboardShortcut(",")
            }
            .controlSize(.small)
        }
    }

    private var states: some View {
        ForEach(Array(model.states.enumerated()), id: \.element.id) {
            index, state in
            stateSection(state)
            if index < model.states.count - 1 {
                Divider()
            }
        }
    }

    private func stateSection(_ state: VMStateEntity) -> some View {
        let runState = model.runState(for: state.id)
        let imageName = model.imageName(for: state)
        return VStack(alignment: .leading, spacing: 4) {
            infoRow(state, imageName: imageName, runState: runState)
            buttonRow(state, runState: runState)
        }
        .padding(.vertical, 3)
    }

    private func infoRow(_ state: VMStateEntity,
                          imageName: String,
                          runState: VMRunState) -> some View {
        HStack(spacing: 6) {
            Image(systemName: statusSymbol(runState))
                .foregroundStyle(statusColor(runState))
            VStack(alignment: .leading, spacing: 0) {
                Text(state.name)
                Text(ViewModel.subtitle(for: state, imageName: imageName, runState: runState))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func buttonRow(_ state: VMStateEntity, runState: VMRunState) -> some View {
        HStack(spacing: 6) {
            if runState.isActive {
                Button("Display") {
                    openWindow(id: "vm-display", value: state.id)
                    NSApp.activate()
                }
                Button("Save") {
                    Task { await model.saveMachineState(state.id) }
                }
                Menu("Stop") {
                    Button("Stop") {
                        Task { await model.stop(state.id) }
                    }
                    Button("Force Stop", role: .destructive) {
                        Task { await model.forceStop(state.id) }
                    }
                }
                .fixedSize()
            } else {
                Button("Start") {
                    Task { await model.start(state.id) }
                }
                Button("Recovery") {
                    Task { await model.start(state.id, recoveryBoot: true) }
                }
            }
            Spacer()
        }
        .controlSize(.small)
    }

    private var footer: some View {
        HStack {
            if model.activeInstall != nil {
                Text("macOS install running — quitting is blocked.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button("Quit") {
                if model.quitRequested() {
                    NSApplication.shared.terminate(nil)
                }
            }
            .keyboardShortcut("q")
            .controlSize(.small)
        }
    }

    private func statusSymbol(_ runState: VMRunState) -> String {
        switch runState {
        case .idle, .error: return "circle"
        case .starting: return "circle.dotted"
        case .running: return "circle.fill"
        case .paused: return "circle.slash"
        case .stopping: return "circle.dotted"
        }
    }

    private func statusColor(_ runState: VMRunState) -> Color {
        switch runState {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .paused: return .yellow
        case .idle: return .secondary
        case .error: return .red
        }
    }
}

extension MenuBarContentView {
    @Observable
    @MainActor
    final class ViewModel {
        private(set) var images: [VMImageEntity] = []
        private(set) var states: [VMStateEntity] = []
        private(set) var activeInstall: LibraryStore.InstallStatus?
        private(set) var isRunning = false
        private(set) var boundAddress: String?
        private(set) var runStates: [UUID: VMRunState] = [:]

        let library: LibraryStore
        let vmManager: VMManagerService
        let server: MCPServerService
        private var cancellables: Set<AnyCancellable> = []

        init(library: LibraryStore, vmManager: VMManagerService, server: MCPServerService) {
            self.library = library
            self.vmManager = vmManager
            self.server = server
            images = library.library.images
            states = library.library.states
            activeInstall = library.activeInstall
            isRunning = server.isRunning
            boundAddress = server.boundAddress
            runStates = vmManager.runStates
            library.$library
                .sink { [weak self] catalog in
                    self?.images = catalog.images
                    self?.states = catalog.states
                }
                .store(in: &cancellables)
            library.$activeInstall
                .sink { [weak self] in self?.activeInstall = $0 }
                .store(in: &cancellables)
            server.$isRunning
                .sink { [weak self] in self?.isRunning = $0 }
                .store(in: &cancellables)
            server.$boundAddress
                .sink { [weak self] in self?.boundAddress = $0 }
                .store(in: &cancellables)
            vmManager.$runStates
                .sink { [weak self] in self?.runStates = $0 }
                .store(in: &cancellables)
        }

        func runState(for stateID: UUID) -> VMRunState {
            runStates[stateID] ?? .idle
        }

        func imageName(for state: VMStateEntity) -> String {
            images.first(where: { $0.id == state.imageID })?.name ?? "unknown image"
        }

        var serverStatusText: String {
            Self.serverStatusText(isRunning: isRunning, boundAddress: boundAddress)
        }

        static func serverStatusText(isRunning: Bool, boundAddress: String?) -> String {
            if isRunning, let address = boundAddress {
                return "MCP Server on \(address)"
            }
            if let address = boundAddress, address.hasPrefix("failed") {
                return "MCP Server \(address)"
            }
            return "MCP Server stopped"
        }

        static func subtitle(for state: VMStateEntity,
                              imageName: String,
                              runState: VMRunState) -> String {
            var parts = [imageName, "\(state.cpuCount) vCPU"]
            switch runState {
            case .idle: break
            case .starting: parts.append("starting…")
            case .running: parts.append("running")
            case .paused: parts.append("paused")
            case .stopping: parts.append("stopping…")
            case .error(let message): parts.append("error: \(message)")
            }
            if state.activeSessionID != nil { parts.append("session") }
            return parts.joined(separator: " · ")
        }

        func start(_ stateID: UUID, recoveryBoot: Bool = false) async {
            await perform {
                try await vmManager.start(stateID: stateID, recoveryBoot: recoveryBoot)
            }
        }

        func stop(_ stateID: UUID) async {
            await perform { _ = try await vmManager.stop(stateID: stateID) }
        }

        func forceStop(_ stateID: UUID) async {
            await perform { try await vmManager.forceStop(stateID: stateID) }
        }

        func saveMachineState(_ stateID: UUID) async {
            await perform { try await vmManager.saveMachineState(stateID: stateID) }
        }

        private func perform(_ body: () async throws -> Void) async {
            do {
                try await body()
            } catch {
                EventLogService.shared.log("Virtualization",
                                    error.localizedDescription, level: .error)
            }
        }

        func quitRequested() -> Bool {
            if activeInstall != nil {
                EventLogService.shared.log(
                    "Library",
                    "Quit blocked: a macOS install is in progress. "
                        + "Wait for it to finish before quitting.",
                    level: .warning)
                return false
            }
            vmManager.prepareForTermination()
            return true
        }
    }
}

#Preview("Menu Bar") {
    let library = previewLibrary()
    let manager = VMManagerService(library: library)
    let grants = GrantedAccessStore(baseDirectory: library.baseDirectory)
    let exchange = ProjectExchangeService(store: library, grants: grants)
    let settings = MCPServerSettingsStore()
    let server = MCPServerService(library: library, vmManager: manager,
                                  exchange: exchange, settings: settings)
    return MenuBarContentView(library: library, vmManager: manager, server: server,
                              grants: grants)
}
