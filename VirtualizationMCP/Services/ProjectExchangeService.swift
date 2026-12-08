import Foundation

/// Manages the Exchange directory: uploaded projects and per-VM project
/// attachments. Attach/detach only ever creates or removes symlinks inside the
/// Exchange root — file contents are never copied, and running VMs pick up the
/// change without a restart because the Exchange root is the mounted share.
@MainActor
final class ProjectExchangeService {
    private let store: LibraryStore
    private let grants: GrantedAccessStore

    init(store: LibraryStore, grants: GrantedAccessStore) {
        self.store = store
        self.grants = grants
    }

    var exchangeURL: URL { store.exchangeDirectory() }
    var uploadsURL: URL { exchangeURL.appendingPathComponent("Uploads", isDirectory: true) }
    var projectsURL: URL { exchangeURL.appendingPathComponent("Projects", isDirectory: true) }

    /// The path a guest sees after mounting the virtiofs share: the tag is a
    /// mount point under /Volumes and the named share becomes a subdirectory.
    static func guestPath(for relativePath: String) -> String {
        "/Volumes/\(VMConfigurationBuilder.exchangeShareTag)"
            + "/\(VMConfigurationBuilder.exchangeShareName)/" + relativePath
    }

    // MARK: - Upload

    /// Materializes a (possibly gzipped) tar archive under `Uploads/<name>`,
    /// replacing any previous upload of the same name; the old content stays
    /// visible until the swap, so guests never see a missing directory.
    func uploadProject(name: String, archiveData: Data) throws -> URL {
        let cleanName = try sanitizedProjectName(name)
        let stagingURL = uploadsURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingURL, withIntermediateDirectories: true)

        let archiveURL = uploadsURL.appendingPathComponent(".archive-\(UUID().uuidString).tar")
        try archiveData.write(to: archiveURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: archiveURL) }

        do {
            try runTar(arguments: ["-xf", archiveURL.path, "-C", stagingURL.path])
            let entries = try FileManager.default.contentsOfDirectory(atPath: stagingURL.path)
            guard !entries.isEmpty else {
                throw LibraryError.io("The uploaded archive is empty.")
            }
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }

        let target = uploadsURL.appendingPathComponent(cleanName, isDirectory: true)
        let displaced = uploadsURL.appendingPathComponent(".staging-old-\(UUID().uuidString)", isDirectory: true)
        do {
            try Self.swapIn(source: stagingURL, target: target, displaced: displaced)
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }
        return target
    }

    // MARK: - Attach / detach

    /// Attaches a project to the Exchange root via symlink. With no host path,
    /// the previously uploaded project of the same name is attached; otherwise
    /// `hostPath` (e.g. a local worktree on this machine) is first cloned into
    /// `Uploads/<name>` — see `cloneIntoUploads`. The clone runs off the main
    /// actor because a real worktree can take minutes to copy. A host path
    /// must be covered by a user grant (see GrantedAccessStore): the sandbox
    /// has no access to arbitrary host folders, and the security scope of
    /// the covering grant is held for exactly the duration of the clone. The
    /// path is kept as the caller's raw string — converting to a URL first
    /// would expand a leading `~` against the container home.
    func attachProject(name: String, hostPath: String? = nil) async throws -> String {
        let cleanName = try sanitizedProjectName(name)
        if let hostPath {
            let covered = try grants.coveringGrant(forHostPath: hostPath)
            let source = covered.sourceURL
            let uploads = uploadsURL
            let isAccessing = covered.scopeURL.startAccessingSecurityScopedResource()
            defer {
                if isAccessing { covered.scopeURL.stopAccessingSecurityScopedResource() }
            }
            try await Task.detached(priority: .userInitiated) {
                try Self.cloneIntoUploads(source, underName: cleanName, uploadsURL: uploads)
            }.value
        } else {
            let uploaded = uploadsURL.appendingPathComponent(cleanName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: uploaded.path) else {
                throw LibraryError.io("No uploaded project named \u{201C}\(cleanName)\u{201D}. Upload it first.")
            }
        }

        let linkURL = projectsURL.appendingPathComponent(cleanName, isDirectory: true)
        if Self.projectExists(at: linkURL) {
            try FileManager.default.removeItem(at: linkURL)
        }
        // virtiofs presents symlinks raw to the guest, which resolves targets
        // against its own filesystem; the Exchange root is the only shared
        // directory, so only a relative target inside it resolves in the guest.
        try FileManager.default.createSymbolicLink(atPath: linkURL.path,
                                                   withDestinationPath: "../Uploads/\(cleanName)")
        return Self.guestPath(for: "Projects/\(cleanName)")
    }

    func detachProject(name: String) throws {
        let cleanName = try sanitizedProjectName(name)
        let linkURL = projectsURL.appendingPathComponent(cleanName, isDirectory: true)
        guard Self.projectExists(at: linkURL) else {
            throw LibraryError.io("No attached project named \u{201C}\(cleanName)\u{201D}.")
        }
        try FileManager.default.removeItem(at: linkURL)
    }

    func listProjects() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: projectsURL.path)) ?? []
        return entries.filter { !$0.hasPrefix(".") }.sorted()
    }

    func listUploads() -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: uploadsURL.path)) ?? []
        return entries.filter { !$0.hasPrefix(".") }.sorted()
    }

    // MARK: - Helpers

    /// Copies `hostPath` into `Uploads/<name>`, replacing any previous upload
    /// of the same name, so the attachment is inside the sole virtiofs shared
    /// directory. `copyItem` performs an APFS copy-on-write clone on APFS
    /// volumes, so unchanged blocks are not duplicated on disk. Static and
    /// nonisolated so it can run off the main actor.
    nonisolated static func cloneIntoUploads(_ hostPath: URL,
                                             underName cleanName: String,
                                             uploadsURL: URL) throws {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: hostPath.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw LibraryError.io("Project directory not found at \(hostPath.path).")
        }

        let target = uploadsURL.appendingPathComponent(cleanName, isDirectory: true)
        var resolvedHost = hostPath
        resolvedHost.resolveSymlinksInPath()
        var resolvedTarget = target
        resolvedTarget.resolveSymlinksInPath()
        if resolvedTarget.path == resolvedHost.path {
            return
        }
        guard !resolvedTarget.path.hasPrefix(resolvedHost.path + "/") else {
            throw LibraryError.io("Cannot attach \(hostPath.path): it contains the "
                                  + "Exchange uploads directory.")
        }

        let stagingURL = uploadsURL.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        let displacedURL = uploadsURL.appendingPathComponent(".staging-old-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.copyItem(at: hostPath, to: stagingURL)
            try swapIn(source: stagingURL, target: target, displaced: displacedURL)
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
            throw error
        }
    }

    /// Replaces `target` with `source` by renaming the old tree aside first,
    /// so a guest reading through the mounted Exchange root sees either the
    /// old or the new content — never a missing directory — and the old tree
    /// is deleted only after the swap. On failure the old tree is restored.
    nonisolated private static func swapIn(source: URL, target: URL, displaced: URL) throws {
        do {
            if projectExists(at: target) {
                try FileManager.default.moveItem(at: target, to: displaced)
            }
            try FileManager.default.moveItem(at: source, to: target)
            if FileManager.default.fileExists(atPath: displaced.path) {
                try FileManager.default.removeItem(at: displaced)
            }
        } catch {
            if !FileManager.default.fileExists(atPath: target.path),
               FileManager.default.fileExists(atPath: displaced.path) {
                try? FileManager.default.moveItem(at: displaced, to: target)
            } else {
                try? FileManager.default.removeItem(at: displaced)
            }
            throw error
        }
    }

    /// True for a real file or directory and for a symlink whether or not its
    /// target still exists — `fileExists(atPath:)` follows symlinks and misses
    /// dangling ones, which would wedge detach and re-attach.
    nonisolated static func projectExists(at url: URL) -> Bool {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            return true
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func sanitizedProjectName(_ name: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz"
                                   + "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let scalars = name.unicodeScalars.filter { allowed.contains($0) }
        let clean = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !clean.isEmpty, clean != "." && clean != ".." else {
            throw LibraryError.invalidName
        }
        return clean
    }

    private func runTar(arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            let message = String(data: data, encoding: .utf8) ?? ""
            throw LibraryError.io("tar failed: \(String(message.prefix(300)))")
        }
    }
}
