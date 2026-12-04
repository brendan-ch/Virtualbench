import Combine
import Foundation

/// In-memory rolling log of component events and errors. Shown in the settings
/// Debug tab and readable by agents through the MCP `read_log` tool, so a
/// failure never needs to interrupt with an alert and agents can debug
/// themselves from the recorded history.
@MainActor
final class EventLogService: ObservableObject {
    enum Level: String, CaseIterable {
        case info
        case warning
        case error
    }

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let component: String
        let level: Level
        let stateID: UUID?
        let message: String
    }

    static let shared = EventLogService()
    static let maximumEntries = 1000

    @Published private(set) var entries: [Entry] = []

    func log(_ component: String, _ message: String,
             level: Level = .info, stateID: UUID? = nil) {
        entries.append(Entry(date: Date(),
                             component: component,
                             level: level,
                             stateID: stateID,
                             message: Self.redact(message)))
        if entries.count > Self.maximumEntries {
            entries.removeFirst(entries.count - Self.maximumEntries)
        }
    }

    /// Entries matching all provided filters, oldest first, trimmed to the
    /// last `limit` entries when a limit is given.
    func entries(level: Level? = nil, component: String? = nil,
                 since: Date? = nil, limit: Int? = nil) -> [Entry] {
        var matching = entries.filter { entry in
            if let component, entry.component.caseInsensitiveCompare(component)
                    != .orderedSame {
                return false
            }
            if let since, entry.date < since {
                return false
            }
            return level == nil || entry.level == level
        }
        if let limit, limit >= 0, limit < matching.count {
            matching = Array(matching.suffix(limit))
        }
        return matching
    }

    func clear() {
        entries.removeAll()
    }

    private static let passwordPattern = try! NSRegularExpression(
        pattern: "(?i)(password\\s*[=:]\\s*)\\S+")
    private static let blobPattern = try! NSRegularExpression(
        pattern: "(?i)\\b[A-Za-z0-9+/]{64,}={0,2}\\b")

    /// Keeps secrets and huge payloads out of the log: password assignments
    /// and long base64-looking runs are replaced before an entry is stored.
    static func redact(_ message: String) -> String {
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        var redacted = passwordPattern.stringByReplacingMatches(
            in: message, range: range, withTemplate: "$1<redacted>")
        let redactedRange = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
        redacted = blobPattern.stringByReplacingMatches(
            in: redacted, range: redactedRange, withTemplate: "<redacted blob>")
        return redacted
    }
}
