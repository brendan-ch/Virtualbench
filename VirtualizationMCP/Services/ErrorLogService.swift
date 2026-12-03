import Combine
import Foundation

/// In-memory rolling log of component errors. Shown in the settings Debug
/// tab so failures never need to interrupt with alerts.
@MainActor
final class ErrorLogService: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let component: String
        let message: String
    }

    static let shared = ErrorLogService()
    static let maximumEntries = 200

    @Published private(set) var entries: [Entry] = []

    func log(_ component: String, _ message: String) {
        entries.append(Entry(date: Date(), component: component, message: message))
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }
}
