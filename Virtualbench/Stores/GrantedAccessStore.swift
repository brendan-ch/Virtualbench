import Combine
import Foundation

/// Host folders the user granted the sandboxed app access to through the
/// Powerbox. Each grant is persisted as a read-only app-scope security-
/// scoped bookmark so the access survives app relaunches; resolution and
/// scope balancing happen per use.
@MainActor
final class GrantedAccessStore: ObservableObject {
    private let fileURL: URL

    @Published private(set) var grants: [GrantedFolderEntity] {
        didSet { persist() }
    }

    private var isPersisting = false

    init(baseDirectory: URL) {
        fileURL = baseDirectory.appendingPathComponent("granted-access.json")
        var loaded: [GrantedFolderEntity]?
        if let data = try? Data(contentsOf: fileURL) {
            loaded = try? Self.decoder.decode([GrantedFolderEntity].self, from: data)
        }
        if loaded == nil, FileManager.default.fileExists(atPath: fileURL.path) {
            let backup = baseDirectory.appendingPathComponent(
                "granted-access.corrupt-\(UUID().uuidString).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            EventLogService.shared.log("GrantedAccess",
                                "Corrupt granted-access.json moved to "
                                    + "\(backup.lastPathComponent); starting with no grants",
                                level: .error)
        }
        grants = loaded ?? []
    }

    /// Records a Powerbox selection as a read-only, app-scope security-scoped
    /// bookmark. `url` comes straight from NSOpenPanel, so the system has
    /// already granted (and started) this launch's access.
    func addGrant(url: URL) throws {
        let bookmark = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil, relativeTo: nil)
        grants.append(GrantedFolderEntity(displayName: url.lastPathComponent,
                                          lastKnownPath: url.path,
                                          bookmark: bookmark))
    }

    func removeGrant(id: UUID) {
        grants.removeAll { $0.id == id }
    }

    /// Resolves the bookmark covering `path`, refreshing stale bookmarks along
    /// the way so grants follow moved or renamed folders, and returns both the
    /// URL whose security scope the caller must balance (`startAccessing`
    /// before touching files, stop after) and the concrete host path to read.
    ///
    /// A path starting with `~` cannot be expanded locally: inside the app
    /// sandbox every home API reports the container home. Instead the tail
    /// after `~` is matched against the granted folder's own path components —
    /// a grant at `/Users/x/Developer` covering `~/Developer/…` implies the
    /// real home `/Users/x` — and the matched form becomes the source path.
    func coveringGrant(forHostPath path: String) throws -> (scopeURL: URL,
                                                            sourceURL: URL,
                                                            entity: GrantedFolderEntity) {
        if path == "~" || path.hasPrefix("~/") {
            return try coveringGrantForTildeRequest(path)
        }
        let requested = GrantedAccess.expandedPath(path)
        let resolvedRequested = URL(fileURLWithPath: requested)
            .resolvingSymlinksInPath().path
        var unresolvable: GrantedFolderEntity?
        for index in grants.indices {
            let grant = grants[index]
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: grant.bookmark,
                                     options: [.withSecurityScope, .withoutUI],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                if Self.covers(requested: requested, resolvedRequested: resolvedRequested,
                               grantPath: grant.lastKnownPath) {
                    unresolvable = grant
                }
                continue
            }
            if stale, let refreshed = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil, relativeTo: nil) {
                grants[index].bookmark = refreshed
                grants[index].lastKnownPath = url.path
            }
            if Self.covers(requested: requested, resolvedRequested: resolvedRequested,
                           grantPath: url.path)
                || Self.covers(requested: requested, resolvedRequested: resolvedRequested,
                               grantPath: grant.lastKnownPath) {
                return (url, URL(fileURLWithPath: requested), grants[index])
            }
        }
        if let unresolvable {
            throw LibraryError.io(
                "The granted folder (last seen at \(unresolvable.lastKnownPath)) could "
                + "not be located; it may have moved, been deleted, or its volume is "
                + "offline. Re-grant it via Grant Project Access…")
        }
        throw Self.noCoverError(requested: requested, grants: grants)
    }

    /// Matches a `~/<tail>` request against each grant's path components:
    /// when a suffix of the grant path equals a prefix of the tail, the
    /// grant implies the real home, and the tail lives under it.
    private func coveringGrantForTildeRequest(_ path: String) throws -> (scopeURL: URL,
                                                                         sourceURL: URL,
                                                                         entity: GrantedFolderEntity) {
        let tail = path.hasPrefix("~/")
            ? path.dropFirst(2).split(separator: "/").map(String.init)
            : []
        for index in grants.indices {
            let grant = grants[index]
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: grant.bookmark,
                                     options: [.withSecurityScope, .withoutUI],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                continue
            }
            if stale, let refreshed = try? url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil, relativeTo: nil) {
                grants[index].bookmark = refreshed
                grants[index].lastKnownPath = url.path
            }
            let grantComponents = url.path.split(separator: "/").map(String.init)
            let anchor = min(grantComponents.count, tail.count)
            for count in stride(from: anchor, through: 1, by: -1)
            where grantComponents.suffix(count) == tail.prefix(count) {
                let candidate = (grantComponents.dropLast(count) + tail)
                    .joined(separator: "/")
                if GrantedAccess.isCovered(requestedPath: "/" + candidate,
                                           grantPath: url.path) {
                    return (url, URL(fileURLWithPath: "/" + candidate), grants[index])
                }
            }
        }
        throw Self.noCoverError(requested: path, grants: grants)
    }

    private static func noCoverError(requested: String,
                                     grants: [GrantedFolderEntity]) -> LibraryError {
        let considered = grants
            .map { "\($0.displayName) at \($0.lastKnownPath)" }
            .joined(separator: "; ")
        EventLogService.shared.log("GrantedAccess",
                            "No grant covers \(requested); grants: "
                                + (considered.isEmpty ? "none" : considered),
                            level: .warning)
        return LibraryError.io(
            "No sandbox grant covers \(requested). Open the menu bar app and choose "
            + "Grant Project Access…, select the folder or an ancestor "
            + "(e.g. ~/Developer), then retry.")
    }

    /// A grant covers when either the expanded or the symlink-resolved
    /// request sits beneath it at a path-component boundary.
    private static func covers(requested: String, resolvedRequested: String,
                               grantPath: String) -> Bool {
        GrantedAccess.isCovered(requestedPath: requested, grantPath: grantPath)
            || GrantedAccess.isCovered(requestedPath: resolvedRequested,
                                        grantPath: grantPath)
    }

    // MARK: - Persistence

    private func persist() {
        guard !isPersisting else { return }
        isPersisting = true
        defer { isPersisting = false }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            let data = try Self.encoder.encode(grants)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            EventLogService.shared.log("GrantedAccess",
                                "Failed to persist grants: \(error.localizedDescription)",
                                level: .error)
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
