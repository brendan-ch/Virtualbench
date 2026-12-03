import Foundation

/// Manages the Exchange directory: uploaded projects and per-VM project
/// attachments. Attach/detach only ever creates or removes symlinks inside the
/// Exchange root — file contents are never copied, and running VMs pick up the
/// change without a restart because the Exchange root is the mounted share.
@MainActor
final class ProjectExchangeService {
    private let store: LibraryStore

    init(store: LibraryStore) {
        self.store = store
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
    /// atomically replacing any previous upload of the same name.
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
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.moveItem(at: stagingURL, to: target)
        return target
    }

    // MARK: - Attach / detach

    /// Attaches a project to the Exchange root via symlink. With no host path,
    /// the previously uploaded project of the same name is attached; otherwise
    /// `hostPath` (e.g. a local worktree on this machine) is attached directly.
    func attachProject(name: String, hostPath: URL? = nil) throws -> String {
        let cleanName = try sanitizedProjectName(name)
        let source: URL
        if let hostPath {
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: hostPath.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw LibraryError.io("Project directory not found at \(hostPath.path).")
            }
            source = hostPath
        } else {
            source = uploadsURL.appendingPathComponent(cleanName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw LibraryError.io("No uploaded project named \u{201C}\(cleanName)\u{201D}. Upload it first.")
            }
        }

        let linkURL = projectsURL.appendingPathComponent(cleanName, isDirectory: true)
        if FileManager.default.fileExists(atPath: linkURL.path) {
            try FileManager.default.removeItem(at: linkURL)
        }
        // virtiofs presents symlinks raw to the guest, so only a relative
        // target inside the mounted Exchange root resolves in the guest;
        // host-path attachments (worktrees outside Exchange) stay absolute
        // and are host-side conveniences that the guest cannot follow.
        let destination = hostPath == nil ? "../Uploads/\(cleanName)" : source.path
        try FileManager.default.createSymbolicLink(atPath: linkURL.path,
                                                   withDestinationPath: destination)
        return Self.guestPath(for: "Projects/\(cleanName)")
    }

    func detachProject(name: String) throws {
        let cleanName = try sanitizedProjectName(name)
        let linkURL = projectsURL.appendingPathComponent(cleanName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: linkURL.path) else {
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
