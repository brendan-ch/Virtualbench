import SwiftUI

struct DebugLogView: View {
    @ObservedObject private var log = ErrorLogService.shared

    var body: some View {
        Group {
            if log.entries.isEmpty {
                ContentUnavailableView(
                    "No Errors Logged",
                    systemImage: "checkmark.circle",
                    description: Text("Component errors appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                entriesList
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text("\(log.entries.count) entr\(log.entries.count == 1 ? "y" : "ies")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear", role: .destructive) {
                    log.clear()
                }
                .disabled(log.entries.isEmpty)
            }
            .padding(8)
        }
    }

    private var entriesList: some View {
        List {
            ForEach(log.entries.reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.date, format: .dateTime
                            .year().month().day()
                            .hour().minute().second())
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Text(entry.component)
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        Spacer()
                    }
                    Text(entry.message)
                        .font(.caption)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
    }
}

#Preview("Debug Log") {
    DebugLogView()
        .frame(width: 440, height: 320)
}
