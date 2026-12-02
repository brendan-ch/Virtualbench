import SwiftUI
import UniformTypeIdentifiers

struct ImagesSectionView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var importerShown = false
    @State private var renameTarget: VMImage?
    @State private var renameText = ""
    @State private var deleteTarget: VMImage?
    @State private var notesTarget: VMImage?
    @State private var notesText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("VM Images").font(.headline)
                Spacer()
                Button {
                    importerShown = true
                } label: {
                    Label("Import Disk Image…", systemImage: "plus")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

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
}

private struct ImageRow: View {
    @EnvironmentObject private var library: LibraryStore
    let image: VMImage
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
                Text("\(stateCount) state(s)" + (image.notes.isEmpty ? "" : " · \(image.notes)"))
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
