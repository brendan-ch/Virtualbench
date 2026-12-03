import SwiftUI

struct ServerSettingsView: View {
    @EnvironmentObject private var settings: MCPServerSettingsStore
    @EnvironmentObject private var server: MCPServerService
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section("MCP Server") {
                HStack {
                    Circle()
                        .fill(server.isRunning ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(server.isRunning
                         ? "Running on \(server.boundAddress ?? "")"
                         : "Stopped")
                    Spacer()
                    if server.isRunning {
                        Button("Stop") { server.stop() }
                    } else {
                        Button("Start") {
                            run { try server.start() }
                        }
                    }
                }
                if server.isRunning {
                    Text("Endpoint: http://\(server.boundAddress ?? "")/mcp")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            Section("Network") {
                HStack {
                    Text("Port")
                    TextField("Port", value: $settings.port, format: .number.grouping(.never))
                        .frame(width: 90)
                    Spacer()
                }
                Toggle("Expose on local network", isOn: $settings.exposeOnLAN)
                Text("By default the server only listens on the loopback interface "
                     + "and is unreachable from other machines. Exposing it lets any "
                     + "agent harness on the local network connect — without "
                     + "authentication.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Apply & Restart") {
                    run {
                        server.stop()
                        try server.start()
                    }
                }
                .disabled(!server.isRunning && settings.port == 0)
            }
        }
        .formStyle(.grouped)
        .alert("Error", isPresented: Binding(get: { errorMessage != nil },
                                            set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func run(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#Preview("Server Settings") {
    let store = LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-settings-\(UUID().uuidString)"))
    let settings = MCPServerSettingsStore()
    let manager = VMManagerService(library: store)
    let exchange = ProjectExchangeService(store: store)
    let server = MCPServerService(library: store, vmManager: manager,
                           exchange: exchange, settings: settings)
    return ServerSettingsView()
        .environmentObject(settings)
        .environmentObject(server)
        .frame(width: 420, height: 320)
}
