import Foundation

/// Pure coverage math for sandbox host-folder grants.
enum GrantedAccess {
    /// Collapses `.`, `..`, duplicate and trailing slashes so a requested
    /// host path can be compared with grant paths. Leading `~` is left to
    /// the store: inside the app sandbox every home API (including the
    /// passwd database) reports the container home, so a tilde request is
    /// resolved against granted folders instead — see
    /// `GrantedAccessStore.coveringGrant(forHostPath:)`.
    static func expandedPath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// True when a grant at `grantPath` covers `requestedPath`: the grant
    /// itself, or anything beneath it at a path-component boundary — never a
    /// sibling that merely shares a string prefix.
    static func isCovered(requestedPath: String, grantPath: String) -> Bool {
        let requested = expandedPath(requestedPath)
        let grant = expandedPath(grantPath)
        guard !requested.isEmpty, !grant.isEmpty else { return false }
        if requested == grant { return true }
        return requested.hasPrefix(grant + "/")
    }
}
