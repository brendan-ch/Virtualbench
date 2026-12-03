import SwiftUI

struct StatesSectionView: View {
    @EnvironmentObject private var library: LibraryStore
    @State private var createTarget: VMImageEntity?
    @State private var editTarget: VMStateEntity?
    @State private var renameTarget: VMStateEntity?
    @State private var renameText = ""
    @State private var deleteTarget: VMStateEntity?
    @State private var resetTarget: VMStateEntity?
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
                EmptyHintView("No VM states. Create one from a VM image.")
            } else {
                List(library.library.states) { state in
                    StateRow(state: state,
                             imageName: library.image(withID: state.imageID)?.name ?? "?",
                             onEdit: { editTarget = state },
                             onRename: {
                                 renameTarget = state
                                 renameText = state.name
                             },
                             onDelete: { deleteTarget = state },
                     onReset: { resetTarget = state })
                }
            }
        }
        .sheet(item: $createTarget) { image in
            CreateStateSheet(image: image, library: library)
        }
        .sheet(item: $editTarget) { state in
            EditStateSheet(state: state, library: library)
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
        .confirmationDialog(
            "Reset state \u{201C}\(resetTarget?.name ?? "")\u{201D} to fresh? "
            + "Everything the guest wrote to its disk is discarded.",
            isPresented: Binding(get: { resetTarget != nil },
                                 set: { if !$0 { resetTarget = nil } }),
            titleVisibility: .visible) {
            Button("Reset to Fresh", role: .destructive) {
                run { try library.resetStateToFresh(resetTarget!.id) }
                resetTarget = nil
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
    @Environment(\.openWindow) private var openWindow
    let state: VMStateEntity
    let imageName: String
    let onEdit: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onReset: () -> Void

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
                Button("Show Display…") {
                    openWindow(id: "vm-display", value: state.id)
                    NSApp.activate()
                }
                .disabled(!library.isStateRunning(state.id))
                Button("Edit…", action: onEdit)
                Button("Rename…", action: onRename)
                Divider()
                Button("Reset to Fresh…", action: onReset)
                Button("Delete…", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}
