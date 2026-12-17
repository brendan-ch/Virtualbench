import Combine
import Observation
import SwiftUI

struct ServerSettingsView: View {
    @State private var model: ViewModel
    @ObservedObject private var settings: MCPServerSettingsStore

    init(server: MCPServerService, settings: MCPServerSettingsStore) {
        self.settings = settings
        _model = State(wrappedValue: ViewModel(server: server, settings: settings))
    }

    var body: some View {
        Form {
            Section("MCP Server") {
                HStack {
                    Circle()
                        .fill(model.isRunning ? Color.green : Color.gray)
                        .frame(width: 8, height: 8)
                    Text(model.isRunning
                         ? "Running on \(model.boundAddress ?? "")"
                         : "Stopped")
                    Spacer()
                    if model.isRunning {
                        Button("Stop") { model.stopServer() }
                    } else {
                        Button("Start") { model.startServer() }
                    }
                }
                if model.isRunning {
                    Text("Endpoint: http://\(model.boundAddress ?? "")/mcp")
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
                    model.applyAndRestart()
                }
                .disabled(!model.canApply)
            }
        }
        .formStyle(.grouped)
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                            set: { if !$0 { model.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

extension ServerSettingsView {
    @Observable
    @MainActor
    final class ViewModel {
        private(set) var isRunning = false
        private(set) var boundAddress: String?
        private(set) var canApply = false
        private(set) var errorMessage: String?

        private let server: MCPServerService
        private let settings: MCPServerSettingsStore
        private var cancellables: Set<AnyCancellable> = []

        init(server: MCPServerService, settings: MCPServerSettingsStore) {
            self.server = server
            self.settings = settings
            isRunning = server.isRunning
            boundAddress = server.boundAddress
            canApply = server.isRunning || settings.port != 0
            server.$isRunning
                .sink { [weak self] in self?.isRunning = $0 }
                .store(in: &cancellables)
            server.$boundAddress
                .sink { [weak self] in self?.boundAddress = $0 }
                .store(in: &cancellables)
            Publishers.CombineLatest(settings.$port, server.$isRunning)
                .sink { [weak self] port, isRunning in
                    self?.canApply = isRunning || port != 0
                }
                .store(in: &cancellables)
        }

        func startServer() {
            do {
                try server.start()
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        func stopServer() {
            server.stop()
        }

        func applyAndRestart() {
            server.stop()
            startServer()
        }

        func dismissError() {
            errorMessage = nil
        }
    }
}

#Preview("Server Settings") {
    let store = LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-settings-\(UUID().uuidString)"))
    let settings = MCPServerSettingsStore()
    let manager = VMManagerService(library: store)
    let exchange = ProjectExchangeService(store: store,
                                          grants: GrantedAccessStore(baseDirectory: store.baseDirectory))
    let server = MCPServerService(library: store, vmManager: manager,
                                  exchange: exchange, settings: settings)
    return ServerSettingsView(server: server, settings: settings)
        .frame(width: 420, height: 320)
}
