import Foundation

/// A host folder whose access the user granted through the Powerbox, kept
/// as a read-only app-scope security-scoped bookmark so the grant survives
/// app relaunches.
struct GrantedFolderEntity: Codable, Identifiable, Equatable {
    var id: UUID
    var displayName: String
    var lastKnownPath: String
    var bookmark: Data
    var grantedAt: Date

    init(id: UUID = UUID(), displayName: String, lastKnownPath: String,
         bookmark: Data, grantedAt: Date = Date()) {
        self.id = id
        self.displayName = displayName
        self.lastKnownPath = lastKnownPath
        self.bookmark = bookmark
        self.grantedAt = grantedAt
    }
}
