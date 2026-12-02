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
