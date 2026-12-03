import SwiftUI
import UniformTypeIdentifiers

struct ImagesSectionView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var importerShown = false
    @State private var restoreImporterShown = false
    @State private var restoreImageURL: URL?
    @State private var downloadTask: Task<Void, Never>?
    @State private var renameTarget: VMImageEntity?
    @State private var renameText = ""
    @State private var deleteTarget: VMImageEntity?
    @State private var notesTarget: VMImageEntity?
    @State private var notesText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("VM Images").font(.headline)
                Spacer()
                Button {
                    downloadTask = runAsync {
                        restoreImageURL = try await library.downloadLatestRestoreImage()
                    }
                } label: {
                    Label("Download Latest macOS…", systemImage: "arrow.down.circle")
                }
                .disabled(library.activeInstall != nil)
                Button {
                    restoreImporterShown = true
                } label: {
                    Label("New from Restore Image…", systemImage: "arrow.down.circle")
                }
                .disabled(library.activeInstall != nil)
                Button {
                    importerShown = true
                } label: {
                    Label("Import Disk Image…", systemImage: "plus")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if let install = library.activeInstall {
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
                            downloadTask?.cancel()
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

            if library.library.images.isEmpty {
                EmptyHintView("No VM images. Import an existing disk image to get started.")
            } else {
                List(library.library.images) { image in
                    ImageRow(image: image,
                             stateCount: library.states(referencing: image.id).count,
                             onRename: {
                                 renameTarget = image
                                 renameText = image.name
                             },
                             onNotes: {
                                 notesTarget = image
                                 notesText = image.notes
                             },
                             onDelete: { deleteTarget = image })
                }
            }
        }
        .fileImporter(isPresented: $importerShown,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            run {
                _ = try library.createImage(name: url.deletingPathExtension().lastPathComponent,
                                        diskSourceURL: url)
            }
        }
        .fileImporter(isPresented: $restoreImporterShown,
                      allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            restoreImageURL = url
        }
        .sheet(item: Binding(
            get: { restoreImageURL.map { RestoreImageBox(url: $0) } },
            set: { if $0 == nil { restoreImageURL = nil } })) { box in
            CreateImageFromRestoreSheet(restoreImageURL: box.url)
        }
        .alert("Rename Image", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                run { try library.renameImage(renameTarget!.id, to: renameText) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .alert("Edit Notes", isPresented: Binding(
            get: { notesTarget != nil },
            set: { if !$0 { notesTarget = nil } })) {
            TextField("Notes", text: $notesText)
            Button("Save") {
                run { try library.updateImage(notesTarget!.id, notes: notesText) }
                notesTarget = nil
            }
            Button("Cancel", role: .cancel) { notesTarget = nil }
        }
        .confirmationDialog(
            "Delete image \u{201C}\(deleteTarget?.name ?? "")\u{201D} and its disk?",
            isPresented: Binding(get: { deleteTarget != nil },
                                 set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                run { try library.deleteImage(deleteTarget!.id) }
                deleteTarget = nil
            }
        }
        .alert("Error", isPresented: Binding(get: { errorMessage != nil },
                                            set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func run(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    private func runAsync(_ body: @escaping () async throws -> Void) -> Task<Void, Never> {
        Task {
            do {
                try await body()
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                errorMessage = error.localizedDescription
            }
        }
    }
}

private struct RestoreImageBox: Identifiable {
    let url: URL
    var id: String { url.path }
}

private struct ImageRow: View {
    @EnvironmentObject private var library: LibraryStore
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
