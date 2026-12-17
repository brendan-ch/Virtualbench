import Foundation

/// Per-state record of the app-run post-setup steps (SSH key install,
/// passwordless sudo, Screen Sharing enable, session hygiene): which have
/// completed, which failed and why, and which step-definition version the
/// record was produced against. A version mismatch discards the record and
/// re-runs every step against the new definitions.
struct ProvisioningEntity: Codable, Equatable {
    var version: Int
    var completed: [String]
    var failed: [String: String]

    init(version: Int = 0,
         completed: [String] = [],
         failed: [String: String] = [:]) {
        self.version = version
        self.completed = completed
        self.failed = failed
    }
}
