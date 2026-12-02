import SwiftUI

@main
struct VirtualizationMCPApp: App {
    @StateObject private var library: LibraryStore

    init() {
        _library = StateObject(wrappedValue: LibraryStore(baseDirectory: LibraryStore.defaultBaseDirectory))
    }

    var body: some Scene {
        MenuBarExtra("Virtualization Environments", systemImage: "cube.transparent") {
            MenuBarContentView()
                .environmentObject(library)
        }
        .menuBarExtraStyle(.window)

        Window("Virtualization Manager", id: "manager") {
            ManagerView()
                .environmentObject(library)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 780, height: 560)
    }
}
