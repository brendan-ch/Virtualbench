import SwiftUI

struct MenuBarContentView: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if library.library.states.isEmpty {
                Text("No VM states yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(library.library.states) { state in
                    let imageName = library.image(withID: state.imageID)?.name ?? "unknown image"
                    HStack(spacing: 6) {
                        Image(systemName: state.activeSessionID == nil ? "circle" : "person.wave.2")
                            .foregroundStyle(.secondary)
                        Text(state.name)
                        Text("· \(imageName)")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
            Divider()
            Button("Open Manager…") {
                openWindow(id: "manager")
                NSApp.activate()
            }
            .keyboardShortcut("o")
            Button("Quit") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(8)
        .frame(width: 260)
    }
}

#Preview("Menu Bar") {
    MenuBarContentView()
        .environmentObject(previewLibrary())
}

private func previewLibrary() -> LibraryStore {
    let base = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-menubar-\(UUID().uuidString)", isDirectory: true)
    let store = LibraryStore(baseDirectory: base)
    guard let source = try? makePreviewDisk() else { return store }
    if let image = try? store.createImage(name: "macOS 27.2 base", diskSourceURL: source) {
        _ = try? store.createState(fromImage: image.id, name: "agent-primary",
                                   cpuCount: 4, memorySizeBytes: 8_589_934_592)
        _ = try? store.setSavedMachineState(store.library.states[0].id,
                                            fileName: "saved.vzvmsave")
        _ = try? store.beginSession(store.library.states[0].id, sessionID: "preview-session")
    }
    return store
}

private func makePreviewDisk() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)-disk.img")
    try LibraryStore.createRawDiskImage(at: url, sizeBytes: 1024)
    return url
}
