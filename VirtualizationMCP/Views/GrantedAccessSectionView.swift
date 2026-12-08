import Combine
import Observation
import SwiftUI

/// Menu-bar surface for sandbox host-folder grants: the Powerbox picker and
/// the list of granted folders with removal, so grants stay discoverable and
/// revocable.
struct GrantedAccessSectionView: View {
    @State private var model: ViewModel

    init(grants: GrantedAccessStore) {
        _model = State(wrappedValue: ViewModel(grants: grants))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button("Grant Project Access…") {
                    model.grantTapped()
                }
                Spacer()
            }
            ForEach(model.grants) { grant in
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(grant.displayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        model.removeGrant(id: grant.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this grant")
                }
            }
            if let errorText = model.errorText {
                Text(errorText)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .controlSize(.small)
    }
}

extension GrantedAccessSectionView {
    @Observable
    @MainActor
    final class ViewModel {
        private(set) var grants: [GrantedFolderEntity] = []
        private(set) var errorText: String?

        let grantsStore: GrantedAccessStore
        private var cancellables: Set<AnyCancellable> = []

        init(grants: GrantedAccessStore) {
            self.grantsStore = grants
            self.grants = grants.grants
            grants.$grants
                .sink { [weak self] in self?.grants = $0 }
                .store(in: &cancellables)
        }

        /// Presents the Powerbox over the menu bar window. The panel only
        /// appears when the user asks for it; the chosen folder is stored as
        /// a security-scoped bookmark, so access persists across app
        /// launches without re-prompting.
        func grantTapped() {
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.message = "Pick a project folder or an ancestor (e.g. ~/Developer). "
                + "Read access persists across app launches; remove grants below."
            panel.prompt = "Grant Access"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            addGrant(url: url)
        }

        func addGrant(url: URL) {
            do {
                errorText = nil
                try grantsStore.addGrant(url: url)
            } catch {
                errorText = error.localizedDescription
                EventLogService.shared.log("GrantedAccess",
                                    error.localizedDescription, level: .error)
            }
        }

        func removeGrant(id: UUID) {
            grantsStore.removeGrant(id: id)
        }
    }
}

#Preview("Granted Access") {
    let library = previewLibrary()
    let grants = GrantedAccessStore(baseDirectory: library.baseDirectory)
    return GrantedAccessSectionView(grants: grants)
}
