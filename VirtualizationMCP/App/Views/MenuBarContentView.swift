import SwiftUI

struct MenuBarContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var vmManager: VMManager
    @EnvironmentObject private var mcpServer: MCPServer
    @Environment(\.openWindow) private var openWindow
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if library.library.states.isEmpty {
                Text("No VM states yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(library.library.states) { state in
                    stateRow(state)
                }
            }
            Divider()
            Toggle("MCP Server", isOn: Binding(
                get: { mcpServer.isRunning },
                set: { on in
                    if on {
                        run { try mcpServer.start() }
                    } else {
                        mcpServer.stop()
                    }
                }))
            if mcpServer.isRunning {
                Text("http://\(mcpServer.boundAddress ?? "")/mcp")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Button("Open Manager…") {
                openWindow(id: "manager")
                NSApp.activate()
            }
            .keyboardShortcut("o")
            if library.activeInstall != nil {
                Text("macOS install running — quitting is blocked.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Button("Quit") {
                if library.activeInstall != nil {
                    errorMessage = "A macOS install is in progress. Wait for it to finish before quitting."
                } else {
                    vmManager.prepareForTermination()
                    NSApplication.shared.terminate(nil)
                }
            }
            .keyboardShortcut("q")
        }
        .padding(8)
        .frame(width: 280)
        .alert("Error", isPresented: Binding(get: { errorMessage != nil },
                                            set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func stateRow(_ state: VMState) -> some View {
        let runState = vmManager.runState(for: state.id)
        let imageName = library.image(withID: state.imageID)?.name ?? "unknown image"
        return HStack(spacing: 6) {
            Image(systemName: statusSymbol(runState))
                .foregroundStyle(statusColor(runState))
            VStack(alignment: .leading, spacing: 0) {
                Text(state.name)
                Text(subtitle(state, imageName: imageName, runState: runState))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Group {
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
                                try vmManager.requestStop(stateID: state.id)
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
            }
            .controlSize(.small)
        }
    }

    private func subtitle(_ state: VMState, imageName: String, runState: VMRunState) -> String {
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
                errorMessage = error.localizedDescription
            }
        }
    }
}

#Preview("Menu Bar") {
    MenuBarContentView()
        .environmentObject(previewLibrary())
        .environmentObject(VMManager(library: previewLibrary()))
}
