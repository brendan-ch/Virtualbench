import SwiftUI
import UniformTypeIdentifiers

struct ManagerView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var section: Section = .images

    enum Section: String, CaseIterable, Identifiable {
        case images, states
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: $section) {
                Text("Images").tag(Section.images)
                Text("States").tag(Section.states)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)

            Divider()

            switch section {
            case .images:
                ImagesSection()
            case .states:
                StatesSection()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#Preview("Manager") {
    ManagerView()
        .environmentObject(previewLibrary())
        .frame(width: 780, height: 560)
}

#Preview("Manager – Empty") {
    ManagerView()
        .environmentObject(LibraryStore(baseDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("preview-empty-\(UUID().uuidString)")))
        .frame(width: 780, height: 560)
}

/// Builds a sample library on disk so previews show realistic content without
/// touching the user's real library.
private func previewLibrary() -> LibraryStore {
    let base = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)", isDirectory: true)
    let store = LibraryStore(baseDirectory: base)
    for (index, name) in ["macOS 27.2 base", "macOS 26.6 base"].enumerated() {
        guard let source = try? makePreviewDisk(named: "disk-\(index).img") else { continue }
        if let image = try? store.createImage(name: name, diskSourceURL: source) {
            _ = try? store.createState(fromImage: image.id, name: "agent-primary",
                                       notes: "default agent runner",
                                       cpuCount: 4, memorySizeBytes: 8_589_934_592)
            _ = try? store.createState(fromImage: image.id, name: "agent-secondary",
                                       cpuCount: 2, memorySizeBytes: 4_294_967_296)
            if let first = store.library.states.first,
               let disk = try? store.addExtraDisk(first.id, sizeBytes: 34_359_738_368) {
                _ = disk
            }
            _ = try? store.setSavedMachineState(
                store.library.states[1].id, fileName: "saved.vzvmsave")
        }
    }
    return store
}

private func makePreviewDisk(named name: String) throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("preview-\(UUID().uuidString)-\(name)")
    try LibraryStore.createRawDiskImage(at: url, sizeBytes: 1024)
    return url
}

// MARK: - Sheet previews

#Preview("Create State Sheet") {
    let store = previewLibrary()
    return CreateStateSheet(image: store.library.images[0])
        .environmentObject(store)
}

#Preview("Edit State Sheet") {
    let store = previewLibrary()
    return EditStateSheet(state: store.library.states[0])
        .environmentObject(store)
}

// MARK: - Images

private struct ImagesSection: View {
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
                emptyHint("No VM images. Import an existing disk image to get started.")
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

// MARK: - States

private struct StatesSection: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var createTarget: VMImage?
    @State private var editTarget: VMState?
    @State private var renameTarget: VMState?
    @State private var renameText = ""
    @State private var deleteTarget: VMState?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("VM States").font(.headline)
                Spacer()
                Menu {
                    ForEach(library.library.images) { image in
                        Button(image.name) { createTarget = image }
                    }
                } label: {
                    Label("New State…", systemImage: "plus")
                }
                .disabled(library.library.images.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if library.library.states.isEmpty {
                emptyHint("No VM states. Create one from a VM image.")
            } else {
                List(library.library.states) { state in
                    StateRow(state: state,
                             imageName: library.image(withID: state.imageID)?.name ?? "?",
                             onEdit: { editTarget = state },
                             onRename: {
                                 renameTarget = state
                                 renameText = state.name
                             },
                             onDelete: { deleteTarget = state })
                }
            }
        }
        .sheet(item: $createTarget) { image in
            CreateStateSheet(image: image)
        }
        .sheet(item: $editTarget) { state in
            EditStateSheet(state: state)
        }
        .alert("Rename State", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                run { try library.renameState(renameTarget!.id, to: renameText) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog(
            "Delete state \u{201C}\(deleteTarget?.name ?? "")\u{201D} and all of its artifacts?",
            isPresented: Binding(get: { deleteTarget != nil },
                                 set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                run { try library.deleteState(deleteTarget!.id) }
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

private struct StateRow: View {
    @EnvironmentObject private var library: LibraryStore
    let state: VMState
    let imageName: String
    let onEdit: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void

    private var memoryGiB: String {
        String(format: "%.1f GiB", Double(state.memorySizeBytes) / 1_073_741_824)
    }

    var body: some View {
        HStack {
            Image(systemName: "cpu")
                .foregroundStyle(.tint)
            VStack(alignment: .leading) {
                Text(state.name).font(.body)
                Text("\(imageName) · \(state.cpuCount) vCPU · \(memoryGiB) · \(state.extraDisks.count) extra disk(s)"
                     + (state.savedStateFileName == nil ? "" : " · saved")
                     + (state.activeSessionID == nil ? "" : " · session active"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("Edit…", action: onEdit)
                Button("Rename…", action: onRename)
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

private struct CreateStateSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let image: VMImage

    @State private var name = ""
    @State private var cpuCount = 4
    @State private var memoryGiB = 8.0
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New VM State from \u{201C}\(image.name)\u{201D}").font(.headline)
            TextField("Name", text: $name)
            HStack {
                Text("vCPUs")
                TextField("vCPUs", value: $cpuCount, format: .number.grouping(.never))
                    .frame(width: 80)
                Text("Memory (GiB)")
                TextField("GiB", value: $memoryGiB, format: .number)
                    .frame(width: 80)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Create") {
                    do {
                        _ = try library.createState(
                            fromImage: image.id,
                            name: name,
                            cpuCount: max(1, cpuCount),
                            memorySizeBytes: UInt64(max(0.5, memoryGiB) * 1_073_741_824))
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

private struct EditStateSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var cpuCount: Int
    @State private var memoryGiB: Double
    @State private var notes: String
    @State private var errorMessage: String?
    let stateID: UUID
    let hasSavedState: Bool

    init(state: VMState) {
        self.stateID = state.id
        self.hasSavedState = state.savedStateFileName != nil
        _cpuCount = State(initialValue: state.cpuCount)
        _memoryGiB = State(initialValue: Double(state.memorySizeBytes) / 1_073_741_824)
        _notes = State(initialValue: state.notes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit VM State").font(.headline)
            if hasSavedState {
                Label("Editing will discard the saved machine state.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Text("vCPUs")
                TextField("vCPUs", value: $cpuCount, format: .number.grouping(.never))
                    .frame(width: 80)
                Text("Memory (GiB)")
                TextField("GiB", value: $memoryGiB, format: .number)
                    .frame(width: 80)
            }
            TextField("Notes", text: $notes)
            ExtraDisksEditor(stateID: stateID)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") {
                    do {
                        try library.configureState(
                            stateID,
                            cpuCount: max(1, cpuCount),
                            memorySizeBytes: UInt64(max(0.5, memoryGiB) * 1_073_741_824),
                            extraDisks: library.state(withID: stateID)?.extraDisks ?? [])
                        try library.updateState(stateID, notes: notes)
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

private struct ExtraDisksEditor: View {
    @EnvironmentObject private var library: LibraryStore
    let stateID: UUID
    @State private var newDiskGiB = 32.0
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Extra disks").font(.subheadline.weight(.medium))
            ForEach(library.state(withID: stateID)?.extraDisks ?? []) { disk in
                HStack {
                    Image(systemName: "internaldrive")
                    Text("\(String(format: "%.1f GiB", Double(disk.sizeBytes) / 1_073_741_824))")
                        .font(.caption)
                    Spacer()
                    Button {
                        run { try library.removeExtraDisk(stateID, diskID: disk.id) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("GiB", value: $newDiskGiB, format: .number)
                    .frame(width: 80)
                Button("Add Disk") {
                    run {
                        _ = try library.addExtraDisk(
                            stateID,
                            sizeBytes: Int64(max(0.1, newDiskGiB) * 1_073_741_824))
                    }
                }
            }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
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

private func emptyHint(_ text: String) -> some View {
    ContentUnavailableView {
        Label("Nothing here", systemImage: "tray")
    } description: {
        Text(text)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
}
