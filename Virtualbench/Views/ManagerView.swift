import SwiftUI

struct ManagerView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var vmManager: VMManagerService
    @State private var section: Section = .images

    enum Section: String, CaseIterable, Identifiable {
        case images, states
        var id: String { rawValue }
    }

    var body: some View {
        TabView(selection: $section) {
            ImagesSectionView(library: library)
                .tabItem { Label("Images", systemImage: "opticaldisc") }
                .tag(Section.images)
            StatesSectionView(library: library, vmManager: vmManager)
                .tabItem { Label("States", systemImage: "cpu") }
                .tag(Section.states)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Manager") {
    let library = previewLibrary()
    ManagerView()
        .environmentObject(library)
        .environmentObject(VMManagerService(library: library))
        .frame(width: 780, height: 560)
}

#if DEBUG
#Preview("Manager – Downloading") {
    let store = previewLibrary()
    store.setActiveInstallForPreview(LibraryStore.InstallStatus(
        imageName: "macOS 27.2", fractionCompleted: 0.37,
        stage: "Downloading restore image (27.2)…", isDownload: true))
    return ManagerView()
        .environmentObject(store)
        .frame(width: 780, height: 560)
}
#endif

#Preview("Manager – Empty") {
    ManagerView()
        .environmentObject(LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("preview-empty-\(UUID().uuidString)")))
        .frame(width: 780, height: 560)
}
