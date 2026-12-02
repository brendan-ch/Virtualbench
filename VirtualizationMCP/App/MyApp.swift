import SwiftUI

@main
struct VirtualizationMCPApp: App {
    @StateObject private var library: LibraryStore
    @StateObject private var vmManager: VMManager
    @StateObject private var serverSettings: MCPServerSettings
    @StateObject private var mcpServer: MCPServer

    init() {
        let store = LibraryStore(baseDirectory: LibraryStore.defaultBaseDirectory)
        let settings = MCPServerSettings()
        let manager = VMManager(library: store)
        let exchange = ProjectExchange(store: store)
        _library = StateObject(wrappedValue: store)
        _vmManager = StateObject(wrappedValue: manager)
        _serverSettings = StateObject(wrappedValue: settings)
        _mcpServer = StateObject(wrappedValue: MCPServer(library: store,
                                                         vmManager: manager,
                                                         exchange: exchange,
                                                         settings: settings))
    }

    var body: some Scene {
        MenuBarExtra("Virtualization Environments", systemImage: "cube.transparent") {
            MenuBarContentView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .environmentObject(mcpServer)
                .task {
                    if !mcpServer.isRunning {
                        try? mcpServer.start()
                    }
                }
        }
        .menuBarExtraStyle(.window)

        Window("Virtualization Manager", id: "manager") {
            ManagerView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 560)

        Settings {
            ServerSettingsView()
                .environmentObject(serverSettings)
                .environmentObject(mcpServer)
                .frame(width: 420)
        }
    }
}
