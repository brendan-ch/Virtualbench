import SwiftUI

struct MenuBarContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var vmManager: VMManagerService
    @EnvironmentObject private var mcpServer: MCPServerService
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            Divider()
            if library.library.states.isEmpty {
                Text("No VM states yet.")
                    .foregroundStyle(.secondary)
            } else {
                states
            }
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
                    .fill(mcpServer.isRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(serverStatusText)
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
        ForEach(Array(library.library.states.enumerated()), id: \.element.id) {
            index, state in
            stateSection(state)
            if index < library.library.states.count - 1 {
                Divider()
            }
        }
    }

    private func stateSection(_ state: VMStateEntity) -> some View {
        let runState = vmManager.runState(for: state.id)
        let imageName = library.image(withID: state.imageID)?.name ?? "unknown image"
        return VStack(alignment: .leading, spacing: 4) {
            infoRow(state, imageName: imageName, runState: runState)
            buttonRow(state, runState: runState)
        }
        .padding(.vertical, 3)
    }

    private func infoRow(_ state: VMStateEntity, imageName: String, runState: VMRunState) -> some View {
        HStack(spacing: 6) {
            Image(systemName: statusSymbol(runState))
                .foregroundStyle(statusColor(runState))
            VStack(alignment: .leading, spacing: 0) {
                Text(state.name)
                Text(subtitle(state, imageName: imageName, runState: runState))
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
                    run {
                        try await vmManager.saveMachineState(stateID: state.id)
                    }
                }
                Menu("Stop") {
                    Button("Stop") {
                        run {
                            _ = try await vmManager.stop(stateID: state.id)
                        }
                    }
                    Button("Force Stop", role: .destructive) {
                        run {
                            try await vmManager.forceStop(stateID: state.id)
                        }
                    }
                }
                .fixedSize()
            } else {
                Button("Start") {
                    run {
                        try await vmManager.start(stateID: state.id)
                    }
                }
            }
            Spacer()
        }
        .controlSize(.small)
    }

    private var footer: some View {
        HStack {
            if library.activeInstall != nil {
                Text("macOS install running — quitting is blocked.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button("Quit") {
                if library.activeInstall != nil {
                    ErrorLogService.shared.log("Library",
                                        "Quit blocked: a macOS install is in progress. "
                                        + "Wait for it to finish before quitting.")
                } else {
                    vmManager.prepareForTermination()
                    NSApplication.shared.terminate(nil)
                }
            }
            .keyboardShortcut("q")
            .controlSize(.small)
        }
    }

    private var serverStatusText: String {
        if mcpServer.isRunning, let address = mcpServer.boundAddress {
            return "MCP Server on \(address)"
        }
        if let address = mcpServer.boundAddress, address.hasPrefix("failed") {
            return "MCP Server \(address)"
        }
        return "MCP Server stopped"
    }

    private func subtitle(_ state: VMStateEntity, imageName: String, runState: VMRunState) -> String {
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

    private func run(_ body: @escaping () async throws -> Void) {
        Task {
            do {
                try await body()
            } catch {
                ErrorLogService.shared.log("Virtualization", error.localizedDescription)
            }
        }
    }
}

#Preview("Menu Bar") {
    MenuBarContentView()
        .environmentObject(previewLibrary())
        .environmentObject(VMManagerService(library: previewLibrary()))
        .environmentObject(previewServer())
}
