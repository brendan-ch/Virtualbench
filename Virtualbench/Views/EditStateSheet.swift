import Observation
import SwiftUI

struct EditStateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: ViewModel

    init(state: VMStateEntity, library: LibraryStore, isRunning: Bool = false) {
        _model = State(wrappedValue: ViewModel(state: state, library: library, isRunning: isRunning))
    }

    var body: some View {
        @Bindable var model = model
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
            HStack {
                Text("Base Storage (GiB)")
                TextField("GiB", value: $model.baseStorageGiB, format: .number)
                    .frame(width: 80)
                    .disabled(model.isRunning)
                Spacer()
                if model.isRunning {
                    Text("Stop the VM to change base storage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if !model.isRunning {
                Text("Base storage cannot be shrunk. The boot disk's partitioning is "
                     + "fixed when the image's macOS was installed, so grown space is "
                     + "usually stranded on installed states — prefer an extra disk "
                     + "for additional storage.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
    @Observable
    @MainActor
    final class ViewModel {
        var cpuCount: Int
        var memoryGiB: Double
        var baseStorageGiB: Double
        var notes: String
        var newDiskGiB = 32.0
        private(set) var disks: [ExtraDiskEntity]
        private(set) var saveErrorMessage: String?
        private(set) var diskErrorMessage: String?

        let isRunning: Bool
        let hasSavedState: Bool
        private let stateID: UUID
        private let library: LibraryStore

        init(state: VMStateEntity, library: LibraryStore, isRunning: Bool = false) {
            stateID = state.id
            self.library = library
            self.isRunning = isRunning
            hasSavedState = state.savedStateFileName != nil
            cpuCount = state.cpuCount
            memoryGiB = Double(state.memorySizeBytes) / 1_073_741_824
            let bounds = try? library.baseStorageBounds(for: state.id)
            baseStorageGiB = Double(bounds?.currentBytes
                                    ?? state.baseStorageSizeBytes ?? 0) / 1_073_741_824
            notes = state.notes
            disks = state.extraDisks
        }

        func save() -> Bool {
            do {
                try library.configureState(
                    stateID,
                    cpuCount: min(max(1, cpuCount), 64),
                    memorySizeBytes: CreateStateSheet.ViewModel.memoryBytes(fromGiB: memoryGiB),
                    extraDisks: library.state(withID: stateID)?.extraDisks ?? [],
                    baseStorageSizeBytes: Self.diskBytes(fromGiB: baseStorageGiB))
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
    @Bindable var model: EditStateSheet.ViewModel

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
