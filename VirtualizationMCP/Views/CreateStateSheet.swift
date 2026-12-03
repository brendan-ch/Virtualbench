import SwiftUI

struct CreateStateSheet: View {
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let image: VMImageEntity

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
                            cpuCount: min(max(1, cpuCount), 64),
                            memorySizeBytes: Self.memoryBytes(fromGiB: memoryGiB))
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

    /// Clamped conversion so a typed extreme value can never trap on
    /// `UInt64(Double)` overflow.
    static func memoryBytes(fromGiB giB: Double) -> UInt64 {
        UInt64((min(max(0.5, giB), 2048)) * 1_073_741_824)
    }
}

#Preview("Create State Sheet") {
    CreateStateSheet(image: previewLibrary().library.images[0])
        .environmentObject(previewLibrary())
}
