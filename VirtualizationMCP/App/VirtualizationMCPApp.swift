import SwiftUI

@main
struct VirtualizationMCPApp: App {
    @StateObject private var library: LibraryStore
    @StateObject private var vmManager: VMManagerService
    @StateObject private var serverSettings: MCPServerSettingsStore
    @StateObject private var mcpServer: MCPServerService
    @StateObject private var grantedAccess: GrantedAccessStore
    private let launchItem = LaunchItemService()

    init() {
        let store = LibraryStore(baseDirectory: LibraryStore.defaultBaseDirectory)
        let grants = GrantedAccessStore(baseDirectory: LibraryStore.defaultBaseDirectory)
        let settings = MCPServerSettingsStore()
        let manager = VMManagerService(library: store)
        let exchange = ProjectExchangeService(store: store, grants: grants)
        _library = StateObject(wrappedValue: store)
        _vmManager = StateObject(wrappedValue: manager)
        _serverSettings = StateObject(wrappedValue: settings)
        _grantedAccess = StateObject(wrappedValue: grants)
        let server = MCPServerService(library: store, vmManager: manager,
                               exchange: exchange, settings: settings)
        _mcpServer = StateObject(wrappedValue: server)
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == nil {
            try? server.start()
        }
    }

    var body: some Scene {
        MenuBarExtra("Virtualization Environments", systemImage: "cube.transparent") {
            MenuBarContentView(library: library, vmManager: vmManager, server: mcpServer,
                               grants: grantedAccess)
        }
        .menuBarExtraStyle(.window)

        Window("Virtualization Manager", id: "manager") {
            ManagerView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 560)
        .defaultLaunchBehavior(.suppressed)

        WindowGroup(id: "vm-display", for: UUID.self) { $displayStateID in
            if let stateID = displayStateID {
                VMDisplayWindowView(stateID: stateID, library: library, vmManager: vmManager)
            }
        }
        .defaultSize(width: 960, height: 640)

        Settings {
            TabView {
                GeneralSettingsView(launchItem: launchItem)
                    .tabItem { Label("General", systemImage: "gearshape") }
                ServerSettingsView(server: mcpServer, settings: serverSettings)
                    .tabItem { Label("Server", systemImage: "server.rack") }
                DebugLogView()
                    .tabItem { Label("Debug", systemImage: "ladybug") }
            }
            .frame(width: 460, height: 360)
        }
    }
}
