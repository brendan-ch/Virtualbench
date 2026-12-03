import Combine
import Observation
import SwiftUI

struct CreateImageFromRestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: ViewModel

    init(restoreImageURL: URL, library: LibraryStore) {
        _model = State(wrappedValue: ViewModel(restoreImageURL: restoreImageURL,
                                               library: library))
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            Text("New VM Image from Restore Image").font(.headline)
            Text(model.restoreImageFileName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if let install = model.activeInstall {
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
                TextField("Name", text: $model.name)
                HStack {
                    Text("Disk size (GiB)")
                    TextField("GiB", value: $model.diskGiB, format: .number)
                        .frame(width: 80)
                    Spacer()
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                    Button("Install macOS") {
                        Task {
                            if await model.install() { dismiss() }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.installStarted)
                }
            }
            if let errorMessage = model.errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 420)
        .interactiveDismissDisabled(model.activeInstall != nil)
    }
}

extension CreateImageFromRestoreSheet {
    @Observable
    @MainActor
    final class ViewModel {
        var name = ""
        var diskGiB = 128.0
        private(set) var errorMessage: String?
        private(set) var installStarted = false
        private(set) var activeInstall: LibraryStore.InstallStatus?

        private let restoreImageURL: URL
        private let library: LibraryStore
        private var cancellables: Set<AnyCancellable> = []

        init(restoreImageURL: URL, library: LibraryStore) {
            self.restoreImageURL = restoreImageURL
            self.library = library
            activeInstall = library.activeInstall
            library.$activeInstall
                .sink { [weak self] in self?.activeInstall = $0 }
                .store(in: &cancellables)
        }

        var restoreImageFileName: String { restoreImageURL.lastPathComponent }

        var resolvedName: String {
            name.isEmpty ? restoreImageURL.deletingPathExtension().lastPathComponent : name
        }

        static func diskBytes(fromGiB giB: Double) -> Int64 {
            Int64(min(max(16, giB), 2048) * 1_073_741_824)
        }

        func install() async -> Bool {
            installStarted = true
            do {
                _ = try await library.createImageFromRestoreImage(
                    name: resolvedName,
                    restoreImageURL: restoreImageURL,
                    diskSizeBytes: Self.diskBytes(fromGiB: diskGiB))
                return true
            } catch {
                installStarted = false
                errorMessage = error.localizedDescription
                return false
            }
        }
    }
}

#Preview("Create Image From Restore – Setup") {
    CreateImageFromRestoreSheet(
        restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"),
        library: LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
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
        restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"),
        library: store)
}
#endif
