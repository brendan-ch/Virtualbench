import Combine
import SwiftUI

struct EditStateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ViewModel

    init(state: VMStateEntity, library: LibraryStore) {
        _model = StateObject(wrappedValue: ViewModel(state: state, library: library))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit VM State").font(.headline)
            if model.hasSavedState {
                Label("Editing will discard the saved machine state.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Text("vCPUs")
                TextField("vCPUs", value: $model.cpuCount, format: .number.grouping(.never))
                    .frame(width: 80)
                Text("Memory (GiB)")
                TextField("GiB", value: $model.memoryGiB, format: .number)
                    .frame(width: 80)
            }
            TextField("Notes", text: $model.notes)
            ExtraDisksEditor(model: model)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") {
                    if model.save() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
            }
            if let errorMessage = model.saveErrorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

extension EditStateSheet {
    @MainActor
    final class ViewModel: ObservableObject {
        @Published var cpuCount: Int
        @Published var memoryGiB: Double
        @Published var notes: String
        @Published var newDiskGiB = 32.0
        @Published private(set) var disks: [ExtraDiskEntity]
        @Published private(set) var saveErrorMessage: String?
        @Published private(set) var diskErrorMessage: String?

        let hasSavedState: Bool
        private let stateID: UUID
        private let library: LibraryStore

        init(state: VMStateEntity, library: LibraryStore) {
            stateID = state.id
            self.library = library
            hasSavedState = state.savedStateFileName != nil
            cpuCount = state.cpuCount
            memoryGiB = Double(state.memorySizeBytes) / 1_073_741_824
            notes = state.notes
            disks = state.extraDisks
        }

        func save() -> Bool {
            do {
                try library.configureState(
                    stateID,
                    cpuCount: min(max(1, cpuCount), 64),
                    memorySizeBytes: CreateStateSheet.ViewModel.memoryBytes(fromGiB: memoryGiB),
                    extraDisks: library.state(withID: stateID)?.extraDisks ?? [])
                try library.updateState(stateID, notes: notes)
                return true
            } catch {
                saveErrorMessage = error.localizedDescription
                return false
            }
        }

        /// Clamped conversion so a typed extreme value can never trap on
        /// `Int64(Double)` overflow.
        static func diskBytes(fromGiB giB: Double) -> Int64 {
            Int64(min(max(0.1, giB), 2048) * 1_073_741_824)
        }

        func addDisk() {
            do {
                _ = try library.addExtraDisk(stateID, sizeBytes: Self.diskBytes(fromGiB: newDiskGiB))
                disks = library.state(withID: stateID)?.extraDisks ?? []
            } catch {
                diskErrorMessage = error.localizedDescription
            }
        }

        func removeDisk(_ diskID: UUID) {
            do {
                try library.removeExtraDisk(stateID, diskID: diskID)
                disks = library.state(withID: stateID)?.extraDisks ?? []
            } catch {
                diskErrorMessage = error.localizedDescription
            }
        }
    }
}

private struct ExtraDisksEditor: View {
    @ObservedObject var model: EditStateSheet.ViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Extra disks").font(.subheadline.weight(.medium))
            ForEach(model.disks) { disk in
                HStack {
                    Image(systemName: "internaldrive")
                    Text(String(format: "%.1f GiB", Double(disk.sizeBytes) / 1_073_741_824))
                        .font(.caption)
                    Spacer()
                    Button {
                        model.removeDisk(disk.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            HStack {
                TextField("GiB", value: $model.newDiskGiB, format: .number)
                    .frame(width: 80)
                Button("Add Disk") {
                    model.addDisk()
                }
            }
            if let errorMessage = model.diskErrorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
    }
}

#Preview("Edit State Sheet") {
    let store = previewLibrary()
    return EditStateSheet(state: store.library.states[0], library: store)
}
