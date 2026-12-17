import XCTest

@MainActor
final class ProjectExchangeServiceTests: LibraryStoreTestCase {
    private var grants: GrantedAccessStore!
    private var exchange: ProjectExchangeService!

    override func setUp() async throws {
        try await super.setUp()
        grants = GrantedAccessStore(baseDirectory: baseDirectory)
        exchange = ProjectExchangeService(store: store, grants: grants)
    }

    private func grantBaseDirectory() throws {
        try FileManager.default.createDirectory(at: baseDirectory,
                                                withIntermediateDirectories: true)
        try grants.addGrant(url: baseDirectory)
    }

    func testAttachHostPathClonesIntoUploadsAndSymlinksRelatively() async throws {
        try grantBaseDirectory()
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "hello".write(to: worktree.appendingPathComponent("README.txt"),
                          atomically: true, encoding: .utf8)

        let guestPath = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)

        XCTAssertEqual(guestPath, ProjectExchangeService.guestPath(for: "Projects/worktree"))
        let upload = exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try String(contentsOf: upload.appendingPathComponent("README.txt"),
                                  encoding: .utf8), "hello")
        let link = exchange.projectsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       "../Uploads/worktree")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: exchange.uploadsURL.appendingPathComponent(".staging-old-x").path))
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.path)).filter { !$0.hasPrefix(".") },
            ["worktree"])
    }

    func testAttachHostPathWithoutGrantThrowsActionableError() async throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "hello".write(to: worktree.appendingPathComponent("README.txt"),
                          atomically: true, encoding: .utf8)

        do {
            _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)
            XCTFail("attaching without a covering grant should fail")
        } catch let error as LibraryError {
            guard case .io(let message) = error else {
                return XCTFail("expected LibraryError.io, got \(error)")
            }
            XCTAssertTrue(message.contains("No sandbox grant covers"),
                          "message should explain the grant: \(message)")
            XCTAssertTrue(message.contains("Grant Project Access"),
                          "message should point at the menu item: \(message)")
        }
        XCTAssertEqual(exchange.listProjects(), [])
    }

    func testAttachHostPathWithForeignGrantStillThrows() async throws {
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let foreign = baseDirectory.appendingPathComponent("foreign", isDirectory: true)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try grants.addGrant(url: foreign)

        do {
            _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)
            XCTFail("attaching under a foreign grant should fail")
        } catch let error as LibraryError {
            guard case .io(let message) = error else {
                return XCTFail("expected LibraryError.io, got \(error)")
            }
            XCTAssertTrue(message.contains("No sandbox grant covers"),
                          "message should explain the grant: \(message)")
        }
        XCTAssertEqual(exchange.listProjects(), [])
    }

    func testAttachTildeHostPathResolvesThroughGrantAndClones() async throws {
        let source = baseDirectory.appendingPathComponent("Source", isDirectory: true)
        let project = source.appendingPathComponent("Timestamp", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "hello".write(to: project.appendingPathComponent("README.txt"),
                          atomically: true, encoding: .utf8)
        try grants.addGrant(url: source)

        let guestPath = try await exchange.attachProject(name: "tildeproj",
                                                         hostPath: "~/Source/Timestamp")

        XCTAssertEqual(guestPath, ProjectExchangeService.guestPath(for: "Projects/tildeproj"))
        let upload = exchange.uploadsURL.appendingPathComponent("tildeproj", isDirectory: true)
        XCTAssertEqual(try String(
            contentsOf: upload.appendingPathComponent("README.txt"),
            encoding: .utf8), "hello")
    }

    func testAttachUploadedProjectUsesRelativeSymlink() async throws {
        let upload = exchange.uploadsURL.appendingPathComponent("demo", isDirectory: true)
        try FileManager.default.createDirectory(at: upload, withIntermediateDirectories: true)
        try "x".write(to: upload.appendingPathComponent("demo.swift"), atomically: true,
                      encoding: .utf8)
        _ = try await exchange.attachProject(name: "demo")

        let link = exchange.projectsURL.appendingPathComponent("demo", isDirectory: true)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       "../Uploads/demo")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.appendingPathComponent("demo").path),
            ["demo.swift"])
    }

    func testAttachHostPathInsideUploadsDoesNotCloneIntoItself() async throws {
        try grantBaseDirectory()
        let upload = exchange.uploadsURL.appendingPathComponent("demo", isDirectory: true)
        try FileManager.default.createDirectory(at: upload, withIntermediateDirectories: true)
        try "x".write(to: upload.appendingPathComponent("demo.swift"), atomically: true,
                      encoding: .utf8)
        _ = try await exchange.attachProject(name: "demo", hostPath: upload.path)

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: upload.path),
                       ["demo.swift"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.path).filter { !$0.hasPrefix(".") }, ["demo"])
    }

    func testAttachUploadsDirectoryAsHostPathThrows() async {
        try? grantBaseDirectory()
        do {
            _ = try await exchange.attachProject(name: "uploads-copy",
                                                 hostPath: exchange.uploadsURL.path)
            XCTFail("attaching a directory that contains the uploads directory should fail")
        } catch {
            XCTAssertTrue(error is LibraryError)
        }
    }

    func testAttachRegularFileAsHostPathThrows() async throws {
        try grantBaseDirectory()
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let file = baseDirectory.appendingPathComponent("not-a-dir.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)

        do {
            _ = try await exchange.attachProject(name: "file", hostPath: file.path)
            XCTFail("attaching a regular file should fail")
        } catch {
            XCTAssertTrue(error is LibraryError)
        }
    }

    func testReattachWithNewHostPathReplacesPreviousUpload() async throws {
        try grantBaseDirectory()
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try "v1".write(to: worktree.appendingPathComponent("version.txt"),
                       atomically: true, encoding: .utf8)
        _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)

        try "v2".write(to: worktree.appendingPathComponent("version.txt"),
                       atomically: true, encoding: .utf8)
        _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)

        let upload = exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true)
        XCTAssertEqual(try String(contentsOf: upload.appendingPathComponent("version.txt"),
                                  encoding: .utf8), "v2")
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(
            atPath: exchange.uploadsURL.path)).filter { !$0.hasPrefix(".") },
            ["worktree"])
    }

    func testDetachRemovesDanglingSymlink() async throws {
        try grantBaseDirectory()
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)
        try FileManager.default.removeItem(
            at: exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true))

        try exchange.detachProject(name: "worktree")

        XCTAssertEqual(exchange.listProjects(), [])
    }

    func testReattachAfterUploadTargetDeletedSucceeds() async throws {
        try grantBaseDirectory()
        let worktree = baseDirectory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)
        try FileManager.default.removeItem(
            at: exchange.uploadsURL.appendingPathComponent("worktree", isDirectory: true))

        _ = try await exchange.attachProject(name: "worktree", hostPath: worktree.path)
        XCTAssertEqual(exchange.listProjects(), ["worktree"])
    }

    func testAttachNonexistentHostPathThrows() async {
        try? grantBaseDirectory()
        let missing = baseDirectory.appendingPathComponent("missing", isDirectory: true)
        do {
            _ = try await exchange.attachProject(name: "missing", hostPath: missing.path)
            XCTFail("attaching a missing directory should fail")
        } catch {
            XCTAssertTrue(error is LibraryError)
        }
    }

    func testDetachUnknownNameThrows() {
        XCTAssertThrowsError(try exchange.detachProject(name: "unknown"))
    }
}
