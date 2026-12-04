import Observation
import SwiftUI

struct GeneralSettingsView: View {
    @State private var model: ViewModel

    init(launchItem: LaunchItemService) {
        _model = State(wrappedValue: ViewModel(launchItem: launchItem))
    }

    var body: some View {
        Form {
            Section("Application") {
                Toggle("Launch at Login", isOn: Binding(
                    get: { model.isEnabled },
                    set: { model.setLaunchAtLogin($0) }))
                Text("Start Virtualization Environments in the menu bar when "
                     + "you log in. The MCP server becomes available "
                     + "immediately; the manager window stays closed until "
                     + "you open it from the menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refresh() }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil },
                                            set: { if !$0 { model.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

extension GeneralSettingsView {
    @Observable
    @MainActor
    final class ViewModel {
        private(set) var isEnabled = false
        private(set) var errorMessage: String?

        private let launchItem: LaunchItemService

        init(launchItem: LaunchItemService) {
            self.launchItem = launchItem
            isEnabled = launchItem.isEnabled
        }

        func refresh() {
            isEnabled = launchItem.isEnabled
        }

        func setLaunchAtLogin(_ enabled: Bool) {
            do {
                if enabled {
                    try launchItem.enable()
                } else {
                    try launchItem.disable()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isEnabled = launchItem.isEnabled
        }

        func dismissError() {
            errorMessage = nil
        }
    }
}

#Preview("General Settings") {
    GeneralSettingsView(launchItem: LaunchItemService())
        .frame(width: 460, height: 300)
}
