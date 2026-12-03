import SwiftUI

struct EditStateSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var cpuCount: Int
    @State private var memoryGiB: Double
    @State private var notes: String
    @State private var errorMessage: String?
    let stateID: UUID
    let hasSavedState: Bool

    init(state: VMStateEntity) {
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
                            cpuCount: min(max(1, cpuCount), 64),
                            memorySizeBytes: CreateStateSheet.memoryBytes(fromGiB: memoryGiB),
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

#Preview("Edit State Sheet") {
    let store = previewLibrary()
    return EditStateSheet(state: store.library.states[0])
        .environmentObject(store)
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
