import SwiftUI

@main
struct VirtualizationMCPApp: App {
    @StateObject private var library: LibraryStore
    @StateObject private var vmManager: VMManager

    init() {
        let store = LibraryStore(baseDirectory: LibraryStore.defaultBaseDirectory)
        _library = StateObject(wrappedValue: store)
        _vmManager = StateObject(wrappedValue: VMManager(library: store))
    }

    var body: some Scene {
        MenuBarExtra("Virtualization Environments", systemImage: "cube.transparent") {
            MenuBarContentView()
                .environmentObject(library)
                .environmentObject(vmManager)
        }
        .menuBarExtraStyle(.window)

        Window("Virtualization Manager", id: "manager") {
            ManagerView()
                .environmentObject(library)
                .environmentObject(vmManager)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 560)
    }
}
