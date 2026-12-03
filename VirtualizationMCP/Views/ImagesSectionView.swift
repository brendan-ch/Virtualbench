import Combine
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct ImagesSectionView: View {
    @State private var model: ViewModel
    @State private var importerShown = false
    @State private var restoreImporterShown = false

    init(library: LibraryStore) {
        _model = State(wrappedValue: ViewModel(library: library))
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                Text("VM Images").font(.headline)
                Spacer()
                Button {
                    model.downloadLatestRestoreImage()
                } label: {
                    Label("Download Latest macOS…", systemImage: "arrow.down.circle")
                }
                .disabled(model.activeInstall != nil)
                Button {
                    restoreImporterShown = true
                } label: {
                    Label("New from Restore Image…", systemImage: "arrow.down.circle")
                }
                .disabled(model.activeInstall != nil)
                Button {
                    importerShown = true
                } label: {
                    Label("Import Disk Image…", systemImage: "plus")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if let install = model.activeInstall {
                HStack(spacing: 8) {
                    if install.fractionCompleted < 0 {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        ProgressView(value: install.fractionCompleted)
                            .progressViewStyle(.linear)
                    }
                    Text("\(install.imageName) · \(install.stage)")
                        .font(.caption)
                        .lineLimit(1)
                    if install.isDownload {
                        Button {
                            model.cancelDownload()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderless)
                        .help("Cancel download")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }

            if model.images.isEmpty {
                EmptyHintView("No VM images. Import an existing disk image to get started.")
            } else {
                List(model.images) { image in
                    ImageRow(image: image,
                             stateCount: model.stateCount(for: image.id),
                             onRename: { model.beginRename(image) },
                             onNotes: { model.beginNotes(image) },
                             onDelete: { model.beginDelete(image) })
                }
            }
        }
        .fileImporter(isPresented: $importerShown,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            model.importDiskImage(from: url)
        }
        .fileImporter(isPresented: $restoreImporterShown,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            model.presentRestoreImage(at: url)
        }
        .sheet(item: Binding(
            get: { model.restoreImageURL.map { RestoreImageBox(url: $0) } },
            set: { if $0 == nil { model.clearRestoreImage() } })) { box in
            CreateImageFromRestoreSheet(restoreImageURL: box.url, library: model.library)
        }
        .alert("Rename Image", isPresented: Binding(
            get: { model.renameTarget != nil },
            set: { if !$0 { model.cancelRename() } })) {
            TextField("Name", text: $model.renameText)
            Button("Rename") { model.commitRename() }
            Button("Cancel", role: .cancel) { model.cancelRename() }
        }
        .alert("Edit Notes", isPresented: Binding(
            get: { model.notesTarget != nil },
            set: { if !$0 { model.cancelNotes() } })) {
            TextField("Notes", text: $model.notesText)
            Button("Save") { model.commitNotes() }
            Button("Cancel", role: .cancel) { model.cancelNotes() }
        }
        .confirmationDialog(
            "Delete image \u{201C}\(model.deleteTarget?.name ?? "")\u{201D} and its disk?",
            isPresented: Binding(get: { model.deleteTarget != nil },
                                 set: { if !$0 { model.cancelDelete() } }),
            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.commitDelete() }
        }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                            set: { if !$0 { model.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

extension ImagesSectionView {
    @Observable
    @MainActor
    final class ViewModel {
        var renameText = ""
        var notesText = ""
        private(set) var images: [VMImageEntity] = []
        private(set) var states: [VMStateEntity] = []
        private(set) var activeInstall: LibraryStore.InstallStatus?
        private(set) var errorMessage: String?
        private(set) var downloadTask: Task<Void, Never>?
        private(set) var renameTarget: VMImageEntity?
        private(set) var notesTarget: VMImageEntity?
        private(set) var deleteTarget: VMImageEntity?
        private(set) var restoreImageURL: URL?

        let library: LibraryStore
        private var cancellables: Set<AnyCancellable> = []

        init(library: LibraryStore) {
            self.library = library
            images = library.library.images
            states = library.library.states
            activeInstall = library.activeInstall
            library.$library
                .sink { [weak self] catalog in
                    self?.images = catalog.images
                    self?.states = catalog.states
                }
                .store(in: &cancellables)
            library.$activeInstall
                .sink { [weak self] in self?.activeInstall = $0 }
                .store(in: &cancellables)
        }

        func stateCount(for imageID: UUID) -> Int {
            states.filter { $0.imageID == imageID }.count
        }

        func importDiskImage(from url: URL) {
            do {
                _ = try library.createImage(
                    name: url.deletingPathExtension().lastPathComponent,
                    diskSourceURL: url)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        func presentRestoreImage(at url: URL) {
            restoreImageURL = url
        }

        func clearRestoreImage() {
            restoreImageURL = nil
        }

        func downloadLatestRestoreImage() {
            downloadTask = Task {
                do {
                    restoreImageURL = try await library.downloadLatestRestoreImage()
                } catch {
                    guard !Self.isCancellation(error) else { return }
                    errorMessage = error.localizedDescription
                }
            }
        }

        func cancelDownload() {
            downloadTask?.cancel()
        }

        static func isCancellation(_ error: Error) -> Bool {
            error is CancellationError || (error as? URLError)?.code == .cancelled
        }

        func beginRename(_ image: VMImageEntity) {
            renameTarget = image
            renameText = image.name
        }

        func commitRename() {
            guard let target = renameTarget else { return }
            do {
                try library.renameImage(target.id, to: renameText)
            } catch {
                errorMessage = error.localizedDescription
            }
            renameTarget = nil
        }

        func cancelRename() {
            renameTarget = nil
        }

        func beginNotes(_ image: VMImageEntity) {
            notesTarget = image
            notesText = image.notes
        }

        func commitNotes() {
            guard let target = notesTarget else { return }
            do {
                try library.updateImage(target.id, notes: notesText)
            } catch {
                errorMessage = error.localizedDescription
            }
            notesTarget = nil
        }

        func cancelNotes() {
            notesTarget = nil
        }

        func beginDelete(_ image: VMImageEntity) {
            deleteTarget = image
        }

        func commitDelete() {
            guard let target = deleteTarget else { return }
            do {
                try library.deleteImage(target.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            deleteTarget = nil
        }

        func cancelDelete() {
            deleteTarget = nil
        }

        func dismissError() {
            errorMessage = nil
        }
    }
}

private struct RestoreImageBox: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct ImageRow: View {
    let image: VMImageEntity
    let stateCount: Int
    let onRename: () -> Void
    let onNotes: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "opticaldisc")
                .foregroundStyle(.tint)
            VStack(alignment: .leading) {
                Text(image.name).font(.body)
                Text("\(stateCount) state(s)"
                     + (image.macOSVersion.map { " · macOS \($0)" } ?? "")
                     + (image.notes.isEmpty ? "" : " · \(image.notes)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("Rename…", action: onRename)
                Button("Edit Notes…", action: onNotes)
                Divider()
                Button("Delete…", action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

#Preview("Images") {
    ImagesSectionView(library: previewLibrary())
        .frame(width: 780, height: 560)
}
