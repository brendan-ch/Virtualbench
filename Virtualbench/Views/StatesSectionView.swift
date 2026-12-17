import Combine
import Observation
import SwiftUI

struct StatesSectionView: View {
    @State private var model: ViewModel

    init(library: LibraryStore, vmManager: VMManagerService) {
        _model = State(wrappedValue: ViewModel(library: library, vmManager: vmManager))
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                Text("VM States").font(.headline)
                Spacer()
                Menu {
                    ForEach(model.images) { image in
                        Button(image.name) { model.beginCreate(from: image) }
                    }
                } label: {
                    Label("New State…", systemImage: "plus")
                }
                .disabled(model.images.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if model.states.isEmpty {
                EmptyHintView("No VM states. Create one from a VM image.")
            } else {
                List(model.states) { state in
                    StateRow(state: state,
                             imageName: model.imageName(for: state),
                             isRunning: model.isRunning(state.id),
                             onStart: { Task { await model.start(state.id) } },
                             onRecovery: { Task { await model.startRecovery(state.id) } },
                             onEdit: { model.beginEdit(state) },
                             onRename: { model.beginRename(state) },
                             onDuplicate: { model.duplicate(state) },
                             onDelete: { model.beginDelete(state) },
                             onReset: { model.beginReset(state) })
                }
            }
        }
        .sheet(item: Binding(get: { model.createTarget },
                             set: { if $0 == nil { model.cancelCreate() } })) { image in
            CreateStateSheet(image: image, library: model.library)
        }
        .sheet(item: Binding(get: { model.editTarget },
                             set: { if $0 == nil { model.cancelEdit() } })) { state in
            EditStateSheet(state: state, library: model.library,
                           isRunning: model.isRunning(state.id))
        }
        .alert("Rename State", isPresented: Binding(
            get: { model.renameTarget != nil },
            set: { if !$0 { model.cancelRename() } })) {
            TextField("Name", text: $model.renameText)
            Button("Rename") { model.commitRename() }
            Button("Cancel", role: .cancel) { model.cancelRename() }
        }
        .confirmationDialog(
            "Delete state \u{201C}\(model.deleteTarget?.name ?? "")\u{201D} and all of its artifacts?",
            isPresented: Binding(get: { model.deleteTarget != nil },
                                 set: { if !$0 { model.cancelDelete() } }),
            titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.commitDelete() }
        }
        .confirmationDialog(
            "Reset state \u{201C}\(model.resetTarget?.name ?? "")\u{201D} to fresh? "
            + "Everything the guest wrote to its disk is discarded.",
            isPresented: Binding(get: { model.resetTarget != nil },
                                 set: { if !$0 { model.cancelReset() } }),
            titleVisibility: .visible) {
            Button("Reset to Fresh", role: .destructive) { model.commitReset() }
        }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                            set: { if !$0 { model.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

extension StatesSectionView {
    @Observable
    @MainActor
    final class ViewModel {
        var renameText = ""
        private(set) var images: [VMImageEntity] = []
        private(set) var states: [VMStateEntity] = []
        private(set) var runStates: [UUID: VMRunState] = [:]
        private(set) var errorMessage: String?
        private(set) var createTarget: VMImageEntity?
        private(set) var editTarget: VMStateEntity?
        private(set) var renameTarget: VMStateEntity?
        private(set) var deleteTarget: VMStateEntity?
        private(set) var resetTarget: VMStateEntity?

        let library: LibraryStore
        let vmManager: VMManagerService
        private var cancellables: Set<AnyCancellable> = []

        init(library: LibraryStore, vmManager: VMManagerService) {
            self.library = library
            self.vmManager = vmManager
            images = library.library.images
            states = library.library.states
            runStates = vmManager.runStates
            vmManager.$runStates
                .sink { [weak self] in self?.runStates = $0 }
                .store(in: &cancellables)
            library.$library
                .sink { [weak self] catalog in
                    self?.images = catalog.images
                    self?.states = catalog.states
                }
                .store(in: &cancellables)
        }

        func imageName(for state: VMStateEntity) -> String {
            images.first(where: { $0.id == state.imageID })?.name ?? "?"
        }

        func isRunning(_ stateID: UUID) -> Bool {
            runStates[stateID]?.isActive ?? false
        }

        func beginCreate(from image: VMImageEntity) {
            createTarget = image
        }

        func start(_ stateID: UUID) async {
            do {
                try await vmManager.start(stateID: stateID)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        func startRecovery(_ stateID: UUID) async {
            do {
                try await vmManager.start(stateID: stateID, recoveryBoot: true)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        func cancelCreate() {
            createTarget = nil
        }

        func beginEdit(_ state: VMStateEntity) {
            editTarget = state
        }

        func cancelEdit() {
            editTarget = nil
        }

        func duplicate(_ state: VMStateEntity) {
            do {
                _ = try library.duplicateState(state.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        func beginRename(_ state: VMStateEntity) {
            renameTarget = state
            renameText = state.name
        }

        func commitRename() {
            guard let target = renameTarget else { return }
            do {
                try library.renameState(target.id, to: renameText)
            } catch {
                errorMessage = error.localizedDescription
            }
            renameTarget = nil
        }

        func cancelRename() {
            renameTarget = nil
        }

        func beginDelete(_ state: VMStateEntity) {
            deleteTarget = state
        }

        func commitDelete() {
            guard let target = deleteTarget else { return }
            do {
                try library.deleteState(target.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            deleteTarget = nil
        }

        func cancelDelete() {
            deleteTarget = nil
        }

        func beginReset(_ state: VMStateEntity) {
            resetTarget = state
        }

        func commitReset() {
            guard let target = resetTarget else { return }
            do {
                try library.resetStateToFresh(target.id)
            } catch {
                errorMessage = error.localizedDescription
            }
            resetTarget = nil
        }

        func cancelReset() {
            resetTarget = nil
        }

        func dismissError() {
            errorMessage = nil
        }
    }
}

private struct StateRow: View {
    @Environment(\.openWindow) private var openWindow
    let state: VMStateEntity
    let imageName: String
    let isRunning: Bool
    let onStart: () -> Void
    let onRecovery: () -> Void
    let onEdit: () -> Void
    let onRename: () -> Void
    let onDuplicate: () -> Void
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
            if !isRunning {
                Button("Start", action: onStart)
                Button("Recovery", action: onRecovery)
            }
            Menu {
                Button("Show Display…") {
                    openWindow(id: "vm-display", value: state.id)
                    NSApp.activate()
                }
                .disabled(!isRunning)
                Button("Edit…", action: onEdit)
                Button("Rename…", action: onRename)
                Button("Duplicate", action: onDuplicate)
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

#Preview("States") {
    let library = previewLibrary()
    StatesSectionView(library: library, vmManager: VMManagerService(library: library))
        .frame(width: 780, height: 560)
}
