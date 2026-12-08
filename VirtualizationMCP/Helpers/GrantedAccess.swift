import Foundation

/// Pure coverage math for sandbox host-folder grants.
enum GrantedAccess {
    /// Expands a leading `~` and collapses `.`, `..`, duplicate and trailing
    /// slashes so a requested host path can be compared with grant paths.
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
