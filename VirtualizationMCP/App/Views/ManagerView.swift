import SwiftUI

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
                ImagesSectionView()
            case .states:
                StatesSectionView()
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
