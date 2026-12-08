import XCTest
@testable import VirtualizationMCP

@MainActor
final class GrantedAccessStoreTests: LibraryStoreTestCase {
    private var grants: GrantedAccessStore!

    override func setUp() async throws {
        try await super.setUp()
        grants = GrantedAccessStore(baseDirectory: baseDirectory)
    }

    private func makeGrantedFolder(named name: String = "Source") throws -> URL {
        let url = baseDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "hello".write(to: url.appendingPathComponent("README.txt"),
                          atomically: true, encoding: .utf8)
        return url
    }

    func testAddGrantPersistsAndSecondInstanceLoadsIt() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        XCTAssertTrue(FileManager.default.fileExists(
            atPath: baseDirectory.appendingPathComponent("granted-access.json").path))
        XCTAssertEqual(grants.grants.count, 1)
        XCTAssertEqual(grants.grants.first?.displayName, "Source")
        XCTAssertEqual(grants.grants.first?.lastKnownPath, folder.path)

        let reloaded = GrantedAccessStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.grants.count, 1)
        XCTAssertEqual(reloaded.grants.first?.id, grants.grants.first?.id)
        XCTAssertEqual(reloaded.grants.first?.lastKnownPath, folder.path)
    }

    func testStoredBookmarkResolvesNotStaleToSameFolder() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        var stale = true
        let url = try URL(resolvingBookmarkData: grants.grants[0].bookmark,
                          options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        XCTAssertFalse(stale)
        XCTAssertEqual(url.resolvingSymlinksInPath().path,
                       folder.resolvingSymlinksInPath().path)
    }

    func testCoveringGrantReturnsGrantForSubpath() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        let covered = try grants.coveringGrant(
            forHostPath: folder.appendingPathComponent("Timestamp").path)
        XCTAssertEqual(covered.entity.id, grants.grants.first?.id)
        XCTAssertEqual(covered.scopeURL.resolvingSymlinksInPath().path,
                       folder.resolvingSymlinksInPath().path)
        XCTAssertEqual(covered.sourceURL.path,
                       folder.appendingPathComponent("Timestamp").path)
    }

    func testCoveringGrantResolvesTildeRequestThroughImpliedHome() throws {
        let folder = try makeGrantedFolder()
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Timestamp", isDirectory: true),
            withIntermediateDirectories: true)
        try grants.addGrant(url: folder)

        let covered = try grants.coveringGrant(
            forHostPath: "~/Source/Timestamp")
        XCTAssertEqual(covered.entity.id, grants.grants.first?.id)
        XCTAssertEqual(covered.sourceURL.resolvingSymlinksInPath().path,
                       folder.appendingPathComponent("Timestamp")
                           .resolvingSymlinksInPath().path)
    }

    func testCoveringGrantTildeRequestWithForeignTailThrows() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        do {
            _ = try grants.coveringGrant(forHostPath: "~/Dev2/project")
            XCTFail("a tilde request no grant implies should throw")
        } catch let error as LibraryError {
            guard case .io(let message) = error else {
                return XCTFail("expected LibraryError.io, got \(error)")
            }
            XCTAssertTrue(message.contains("~/Dev2/project"),
                          "message should echo the request: \(message)")
        }
    }

    func testCoveringGrantThrowsActionableErrorForUncoveredPath() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        do {
            _ = try grants.coveringGrant(
                forHostPath: baseDirectory.appendingPathComponent("Dev2").path)
            XCTFail("an uncovered path should throw")
        } catch let error as LibraryError {
            guard case .io(let message) = error else {
                return XCTFail("expected LibraryError.io, got \(error)")
            }
            XCTAssertTrue(message.contains("No sandbox grant covers"),
                          "message should explain the grant: \(message)")
            XCTAssertTrue(message.contains("Grant Project Access"),
                          "message should point at the menu item: \(message)")
        }
    }

    func testCoveringGrantThrowsForEmptyStore() throws {
        XCTAssertThrowsError(try grants.coveringGrant(
            forHostPath: baseDirectory.appendingPathComponent("anything").path))
    }

    func testCoveringGrantMatchesThroughSymlinkedRequestPath() throws {
        let folder = try makeGrantedFolder()
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("Timestamp", isDirectory: true),
            withIntermediateDirectories: true)
        let link = baseDirectory.appendingPathComponent("DevLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path,
                                                    withDestinationPath: folder.path)
        try grants.addGrant(url: folder)

        let covered = try grants.coveringGrant(
            forHostPath: link.appendingPathComponent("Timestamp").path)
        XCTAssertEqual(covered.entity.id, grants.grants.first?.id)
    }

    func testNoCoverFailureLogsConsideredGrants() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)

        XCTAssertThrowsError(try grants.coveringGrant(
            forHostPath: baseDirectory.appendingPathComponent("Dev2").path))
        XCTAssertTrue(EventLogService.shared.entries.contains {
            $0.message.contains("No grant covers")
                && $0.message.contains("Source at \(folder.path)")
        })
    }

    func testCoveringGrantReportsUnresolvableBookmarkForCoveringLastKnownPath() throws {
        let folder = try makeGrantedFolder()
        let entity = GrantedFolderEntity(displayName: "Source",
                                         lastKnownPath: folder.path,
                                         bookmark: Data([0x01, 0x02, 0x03]))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode([entity])
        try data.write(to: baseDirectory.appendingPathComponent("granted-access.json"),
                       options: .atomic)

        let store = GrantedAccessStore(baseDirectory: baseDirectory)
        XCTAssertEqual(store.grants.count, 1)

        do {
            _ = try store.coveringGrant(
                forHostPath: folder.appendingPathComponent("Timestamp").path)
            XCTFail("an unresolvable bookmark should throw")
        } catch let error as LibraryError {
            guard case .io(let message) = error else {
                return XCTFail("expected LibraryError.io, got \(error)")
            }
            XCTAssertTrue(message.contains("could not be located"),
                          "message should explain the stale grant: \(message)")
            XCTAssertTrue(message.contains(folder.lastPathComponent),
                          "message should hint the last known path: \(message)")
        }
    }

    func testRemoveGrantPersists() throws {
        let folder = try makeGrantedFolder()
        try grants.addGrant(url: folder)
        let other = try makeGrantedFolder(named: "Other")
        try grants.addGrant(url: other)

        grants.removeGrant(id: grants.grants[0].id)
        XCTAssertEqual(grants.grants.map(\.displayName), ["Other"])

        let reloaded = GrantedAccessStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.grants.map(\.displayName), ["Other"])
    }

    func testCorruptStoreFileStartsEmptyAndBacksUp() throws {
        try FileManager.default.createDirectory(at: baseDirectory,
                                                withIntermediateDirectories: true)
        try Data("not json".utf8).write(
            to: baseDirectory.appendingPathComponent("granted-access.json"))

        let store = GrantedAccessStore(baseDirectory: baseDirectory)
        XCTAssertEqual(store.grants, [])
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: baseDirectory.path)) ?? []
        XCTAssertTrue(entries.contains { $0.hasPrefix("granted-access.corrupt-") },
                      "corrupt file should be moved aside, entries: \(entries)")
    }
}
