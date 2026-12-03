import SwiftUI
import UniformTypeIdentifiers

struct CreateImageFromRestoreSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let restoreImageURL: URL

    @State private var name = ""
    @State private var diskGiB = 128.0
    @State private var errorMessage: String?
    @State private var installStarted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New VM Image from Restore Image").font(.headline)
            Text(restoreImageURL.lastPathComponent)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let install = library.activeInstall {
                if install.fractionCompleted < 0 {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(install.stage).font(.caption)
                    }
                } else {
                    ProgressView(value: install.fractionCompleted) {
                        Text("\(install.stage) (\(Int(install.fractionCompleted * 100))%)")
                    }
                    .progressViewStyle(.linear)
                }
                Text("This can take a while; do not quit the app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                TextField("Name", text: $name)
                HStack {
                    Text("Disk size (GiB)")
                    TextField("GiB", value: $diskGiB, format: .number)
                        .frame(width: 80)
                    Spacer()
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                    Button("Install macOS") {
                        installStarted = true
                        Task {
                            do {
                                _ = try await library.createImageFromRestoreImage(
                                    name: name.isEmpty
                                        ? restoreImageURL.deletingPathExtension().lastPathComponent
                                        : name,
                                    restoreImageURL: restoreImageURL,
                                    diskSizeBytes: Int64(min(max(16, diskGiB), 2048) * 1_073_741_824))
                                dismiss()
                            } catch {
                                installStarted = false
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(installStarted)
                }
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 420)
        .interactiveDismissDisabled(library.activeInstall != nil)
    }
}

#Preview("Create Image From Restore – Setup") {
    CreateImageFromRestoreSheet(
        restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"))
        .environmentObject(LibraryStore(
            baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("preview-restore-\(UUID().uuidString)")))
}

#if DEBUG
#Preview("Create Image From Restore – Installing") {
    let store = LibraryStore(
        baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("preview-restore-\(UUID().uuidString)"))
    store.setActiveInstallForPreview(LibraryStore.InstallStatus(imageID: nil,
                                                               imageName: "macOS 27.2",
                                                               fractionCompleted: 0.42,
                                                               stage: "Installing macOS…"))
    return CreateImageFromRestoreSheet(
        restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"))
        .environmentObject(store)
}
#endif
