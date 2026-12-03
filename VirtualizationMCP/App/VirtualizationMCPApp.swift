import SwiftUI

@main
struct VirtualizationMCPApp: App {
    @StateObject private var library: LibraryStore
    @StateObject private var vmManager: VMManagerService
    @StateObject private var serverSettings: MCPServerSettingsStore
    @StateObject private var mcpServer: MCPServerService

    init() {
        let store = LibraryStore(baseDirectory: LibraryStore.defaultBaseDirectory)
        let settings = MCPServerSettingsStore()
        let manager = VMManagerService(library: store)
        let exchange = ProjectExchangeService(store: store)
        _library = StateObject(wrappedValue: store)
        _vmManager = StateObject(wrappedValue: manager)
        _serverSettings = StateObject(wrappedValue: settings)
        let server = MCPServerService(library: store, vmManager: manager,
                               exchange: exchange, settings: settings)
        _mcpServer = StateObject(wrappedValue: server)
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == nil {
            try? server.start()
        }
    }

    var body: some Scene {
        MenuBarExtra("Virtualization Environments", systemImage: "cube.transparent") {
            MenuBarContentView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .environmentObject(mcpServer)
        }
        .menuBarExtraStyle(.window)

        Window("Virtualization Manager", id: "manager") {
            ManagerView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 560)

        WindowGroup(id: "vm-display", for: UUID.self) { $displayStateID in
            if let stateID = displayStateID {
                VMDisplayWindowView(stateID: stateID)
                    .environmentObject(library)
                    .environmentObject(vmManager)
            }
        }
        .defaultSize(width: 960, height: 640)

        Settings {
            TabView {
                ServerSettingsView()
                    .tabItem { Label("Server", systemImage: "server.rack") }
                DebugLogView()
                    .tabItem { Label("Debug", systemImage: "ladybug") }
            }
            .frame(width: 460, height: 360)
            .environmentObject(serverSettings)
            .environmentObject(mcpServer)
        }
    }
}
