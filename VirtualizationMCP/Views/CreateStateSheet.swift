import Combine
import SwiftUI

struct CreateStateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ViewModel

    init(image: VMImageEntity, library: LibraryStore) {
        _model = StateObject(wrappedValue: ViewModel(image: image, library: library))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New VM State from \u{201C}\(model.imageName)\u{201D}").font(.headline)
            TextField("Name", text: $model.name)
            HStack {
                Text("vCPUs")
                TextField("vCPUs", value: $model.cpuCount, format: .number.grouping(.never))
                    .frame(width: 80)
                Text("Memory (GiB)")
                TextField("GiB", value: $model.memoryGiB, format: .number)
                    .frame(width: 80)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Create") {
                    if model.create() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
            }
            if let errorMessage = model.errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

extension CreateStateSheet {
    @MainActor
    final class ViewModel: ObservableObject {
        @Published var name = ""
        @Published var cpuCount = 4
        @Published var memoryGiB = 8.0
        @Published private(set) var errorMessage: String?

        private let image: VMImageEntity
        private let library: LibraryStore

        init(image: VMImageEntity, library: LibraryStore) {
            self.image = image
            self.library = library
        }

        var imageName: String { image.name }

        /// Clamped conversion so a typed extreme value can never trap on
        /// `UInt64(Double)` overflow.
        static func memoryBytes(fromGiB giB: Double) -> UInt64 {
            UInt64((min(max(0.5, giB), 2048)) * 1_073_741_824)
        }

        func create() -> Bool {
            do {
                _ = try library.createState(fromImage: image.id,
                                            name: name,
                                            cpuCount: min(max(1, cpuCount), 64),
                                            memorySizeBytes: Self.memoryBytes(fromGiB: memoryGiB))
                return true
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
    }
}

#Preview("Create State Sheet") {
    let store = previewLibrary()
    return CreateStateSheet(image: store.library.images[0], library: store)
}
