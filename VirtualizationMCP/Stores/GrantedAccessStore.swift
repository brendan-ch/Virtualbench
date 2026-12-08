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
    /// the way so grants follow moved or renamed folders. The returned URL
    /// still needs explicit scope balancing by the caller:
    /// `startAccessingSecurityScopedResource()` before touching files, stop
    /// after.
    func coveringGrant(forHostPath path: String) throws -> (entity: GrantedFolderEntity,
                                                            url: URL) {
        let requested = GrantedAccess.expandedPath(path)
        var unresolvable: GrantedFolderEntity?
        for index in grants.indices {
            let grant = grants[index]
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: grant.bookmark,
                                     options: [.withSecurityScope, .withoutUI],
                                     relativeTo: nil,
                                     bookmarkDataIsStale: &stale) else {
                if GrantedAccess.isCovered(requestedPath: requested,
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
            if GrantedAccess.isCovered(requestedPath: requested, grantPath: url.path)
                || GrantedAccess.isCovered(requestedPath: requested,
                                           grantPath: grant.lastKnownPath) {
                return (grants[index], url)
            }
        }
        if let unresolvable {
            throw LibraryError.io(
                "The granted folder (last seen at \(unresolvable.lastKnownPath)) could "
                + "not be located; it may have moved, been deleted, or its volume is "
                + "offline. Re-grant it via Grant Project Access…")
        }
        throw LibraryError.io(
            "No sandbox grant covers \(requested). Open the menu bar app and choose "
            + "Grant Project Access…, select the folder or an ancestor "
            + "(e.g. ~/Developer), then retry.")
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
