import XCTest

@MainActor
final class ProjectExchangeServiceTests: LibraryStoreTestCase {
    private var exchange: ProjectExchangeService { ProjectExchangeService(store: store) }

    func testAttachHostPathClonesIntoUploadsAndSymlinksRelatively() throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "hello".write(to: worktree.appendingPathComponent("README.txt"),
                          atomically: true, encoding: .utf8)

        let guestPath = try exchange.attachProject(name: "worktree", hostPath: worktree)

        XCTAssertEqual(guestPath, ProjectExchangeService.guestPath(for: "Projects/worktree"))
        let upload = exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try String(contentsOf: upload.appendingPathComponent("README.txt"),
                                  encoding: .utf8), "hello")
        let link = exchange.projectsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       "../Uploads/worktree")
    }

    func testAttachUploadedProjectUsesRelativeSymlink() throws {
        _ = try exchange.uploadProject(name: "demo",
                                   archiveData: try makeArchive(files: ["demo.swift"]))
        _ = try exchange.attachProject(name: "demo")

        let link = exchange.projectsURL.appendingPathComponent("demo", isDirectory: true)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       "../Uploads/demo")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.appendingPathComponent("demo").path),
            ["demo.swift"])
    }

    func testAttachHostPathInsideUploadsDoesNotCloneIntoItself() throws {
        _ = try exchange.uploadProject(name: "demo",
                                   archiveData: try makeArchive(files: ["demo.swift"]))
        let upload = exchange.uploadsURL.appendingPathComponent("demo", isDirectory: true)
        _ = try exchange.attachProject(name: "demo", hostPath: upload)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: upload.path),
                       ["demo.swift"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.path).filter { !$0.hasPrefix(".") }, ["demo"])
    }

    func testReattachWithNewHostPathReplacesPreviousUpload() throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "v1".write(to: worktree.appendingPathComponent("version.txt"),
                       atomically: true, encoding: .utf8)
        _ = try exchange.attachProject(name: "worktree", hostPath: worktree)

        try "v2".write(to: worktree.appendingPathComponent("version.txt"),
                       atomically: true, encoding: .utf8)
        _ = try exchange.attachProject(name: "worktree", hostPath: worktree)

        let upload = exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try String(contentsOf: upload.appendingPathComponent("version.txt"),
                                  encoding: .utf8), "v2")
    }

    func testDetachRemovesDanglingSymlink() throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        _ = try exchange.attachProject(name: "worktree", hostPath: worktree)
        try FileManager.default.removeItem(
            at: exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true))

        try exchange.detachProject(name: "worktree")

        XCTAssertEqual(exchange.listProjects(), [])
    }

    func testReattachAfterUploadTargetDeletedSucceeds() throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        _ = try exchange.attachProject(name: "worktree", hostPath: worktree)
        try FileManager.default.removeItem(
            at: exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true))

        XCTAssertNoThrow(try exchange.attachProject(name: "worktree", hostPath: worktree))
        XCTAssertEqual(exchange.listProjects(), ["worktree"])
    }

    func testAttachNonexistentHostPathThrows() {
        let missing = baseDirectory.appendingPathComponent("missing", isDirectory: true)
        XCTAssertThrowsError(try exchange.attachProject(name: "missing", hostPath: missing))
    }

    func testDetachUnknownNameThrows() {
        XCTAssertThrowsError(try exchange.detachProject(name: "unknown"))
    }

    func testUploadProjectMaterializesArchiveAndReplacesPrevious() throws {
        _ = try exchange.uploadProject(name: "demo",
                                   archiveData: try makeArchive(files: ["a.swift"]))
        _ = try exchange.uploadProject(name: "demo",
                                   archiveData: try makeArchive(files: ["b.swift"]))

        let upload = exchange.uploadsURL.appendingPathComponent("demo", isDirectory: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: upload.path),
                       ["b.swift"])
        XCTAssertEqual(exchange.listUploads(), ["demo"])
    }

    private func makeArchive(files: [String]) throws -> Data {
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-tar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for file in files {
            try "x".write(to: source.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-tar-\(UUID().uuidString).tar")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: archive)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-cf", archive.path, "-C", source.path, "."]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LibraryError.io("test tar failed with status \(process.terminationStatus)")
        }
        return try Data(contentsOf: archive)
    }
}
