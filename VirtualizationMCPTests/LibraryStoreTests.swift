import XCTest

/// Shared fixture: a fresh temporary base directory per test.
@MainActor
class LibraryStoreTestCase: XCTestCase {
    var baseDirectory: URL!
    var store: LibraryStore!

    override func setUp() async throws {
        baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-tests-\(UUID().uuidString)", isDirectory: true)
        store = LibraryStore(baseDirectory: baseDirectory)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: baseDirectory)
        baseDirectory = nil
        store = nil
    }

    /// Creates a fake source disk file and imports it as an image.
    func makeImage(name: String = "Test Image") throws -> VMImageEntity {
        let source = baseDirectory.appendingPathComponent("source-\(UUID().uuidString).img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 64 * 1_048_576)
        return try store.createImage(name: name, diskSourceURL: source)
    }
}

@MainActor
final class ImageCRUDTests: LibraryStoreTestCase {
    func testCreateImageImportsDiskIntoLibrary() throws {
        let image = try makeImage(name: "Base")
        XCTAssertTrue(libraryContains(image))
        XCTAssertTrue(try FileManager.default.fileExists(atPath: store.imageDiskURL(image.id).path))
        XCTAssertEqual(sourceDiskRemovedAfterImport(image), true)
    }

    func testRenameImage() throws {
        let image = try makeImage()
        try store.renameImage(image.id, to: "Renamed")
        XCTAssertEqual(store.image(withID: image.id)?.name, "Renamed")
    }

    func testUpdateImageNotes() throws {
        let image = try makeImage()
        try store.updateImage(image.id, notes: "scratch space")
        XCTAssertEqual(store.image(withID: image.id)?.notes, "scratch space")
    }

    func testRenameRejectsBlankName() throws {
        let image = try makeImage()
        XCTAssertThrowsError(try store.renameImage(image.id, to: "   "))
    }

    func testDeleteImageRemovesDirectory() throws {
        let image = try makeImage()
        try store.deleteImage(image.id)
        XCTAssertNil(store.image(withID: image.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.imageDirectory(image.id).path))
    }

    func testDeleteImageBlockedWhileReferenced() throws {
        let image = try makeImage()
        _ = try store.createState(fromImage: image.id, name: "s1",
                                  cpuCount: 4, memorySizeBytes: 4 * 1_048_576 * 1_048_576)
        XCTAssertThrowsError(try store.deleteImage(image.id)) { error in
            guard case LibraryError.imageInUse(_, let count) = error as! LibraryError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertEqual(count, 1)
        }
    }

    func testDeleteUnknownImageThrows() throws {
        XCTAssertThrowsError(try store.deleteImage(UUID()))
    }

    private func libraryContains(_ image: VMImageEntity) -> Bool {
        store.image(withID: image.id) != nil
    }

    private func sourceDiskRemovedAfterImport(_ image: VMImageEntity) -> Bool {
        // The import moves the file, so the original name is gone.
        !FileManager.default.fileExists(
            atPath: baseDirectory.appendingPathComponent(image.diskFileName).path)
    }
}

@MainActor
final class StateCRUDTests: LibraryStoreTestCase {
    func testCreateStateWritesMachineIdentifier() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "agent-1",
                                          cpuCount: 2,
                                          memorySizeBytes: 2_147_483_648)
        XCTAssertEqual(store.state(withID: state.id)?.imageID, image.id)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.stateDirectory(state.id)
                .appendingPathComponent("MachineIdentifier.data").path))
    }

    func testCreateStateRejectsUnknownImage() throws {
        XCTAssertThrowsError(try store.createState(fromImage: UUID(), name: "x",
                                                   cpuCount: 1, memorySizeBytes: 1))
    }

    func testCreateStateRejectsBlankName() throws {
        let image = try makeImage()
        XCTAssertThrowsError(try store.createState(fromImage: image.id, name: "  ",
                                                   cpuCount: 1, memorySizeBytes: 1))
    }

    func testRenameState() throws {
        let state = try makeState()
        try store.renameState(state.id, to: "renamed-state")
        XCTAssertEqual(store.state(withID: state.id)?.name, "renamed-state")
    }

    func testConfigureStateDiscardsSavedState() throws {
        let state = try makeState()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")
        XCTAssertNotNil(store.state(withID: state.id)?.savedStateFileName)

        try store.configureState(state.id, cpuCount: 8,
                                 memorySizeBytes: 8_589_934_592, extraDisks: [])
        XCTAssertEqual(store.state(withID: state.id)?.cpuCount, 8)
        XCTAssertNil(store.state(withID: state.id)?.savedStateFileName)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stateDirectory(state.id).appendingPathComponent("saved.vzvmsave").path))
    }

    func testConfigureStateBlockedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { [stateID = state.id] id in id == stateID }
        XCTAssertThrowsError(try store.configureState(state.id, cpuCount: 8,
                                                      memorySizeBytes: 1, extraDisks: []))
        store.isStateRunning = { _ in false }
    }

    func testExtraDiskLifecycle() throws {
        let state = try makeState()
        let disk = try store.addExtraDisk(state.id, sizeBytes: 16_777_216)
        XCTAssertEqual(store.state(withID: state.id)?.extraDisks.count, 1)

        let diskURL = store.stateDirectory(state.id).appendingPathComponent(disk.fileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: diskURL.path)
        XCTAssertEqual(attributes[.size] as? Int64, 16_777_216)

        try store.removeExtraDisk(state.id, diskID: disk.id)
        XCTAssertEqual(store.state(withID: state.id)?.extraDisks.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: diskURL.path))
    }

    func testAddExtraDiskBlockedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { [stateID = state.id] id in id == stateID }
        XCTAssertThrowsError(try store.addExtraDisk(state.id, sizeBytes: 1024))
        store.isStateRunning = { _ in false }
    }

    func testDeleteStateRemovesDirectory() throws {
        let state = try makeState()
        let directory = store.stateDirectory(state.id)
        try store.deleteState(state.id)
        XCTAssertNil(store.state(withID: state.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testDeleteStateBlockedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { [stateID = state.id] id in id == stateID }
        XCTAssertThrowsError(try store.deleteState(state.id)) { error in
            XCTAssertEqual(error as? LibraryError, .stateRunning(state.id))
        }
        store.isStateRunning = { _ in false }
    }

    private func makeState(name: String = "agent") throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: name,
                                     cpuCount: 4, memorySizeBytes: 4_294_967_296)
    }
}

@MainActor
final class SessionLeaseTests: LibraryStoreTestCase {
    func testBeginAndEndSession() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 1_048_576)

        try store.beginSession(state.id, sessionID: "session-a")
        XCTAssertEqual(store.state(withID: state.id)?.activeSessionID, "session-a")

        try store.endSession(state.id, sessionID: "session-a")
        XCTAssertNil(store.state(withID: state.id)?.activeSessionID)
    }

    func testSecondSessionRejected() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 1_048_576)
        try store.beginSession(state.id, sessionID: "session-a")
        XCTAssertThrowsError(try store.beginSession(state.id, sessionID: "session-b"))
        // The original owner can re-claim idempotently.
        try store.beginSession(state.id, sessionID: "session-a")
    }

    func testNonOwnerCannotEndSession() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 1_048_576)
        try store.beginSession(state.id, sessionID: "session-a")
        XCTAssertThrowsError(try store.endSession(state.id, sessionID: "session-b"))
        XCTAssertEqual(store.state(withID: state.id)?.activeSessionID, "session-a")
    }
}

@MainActor
final class PersistenceTests: LibraryStoreTestCase {
    func testCatalogRoundTripAcrossStoreInstances() throws {
        let image = try makeImage(name: "Round Trip")
        let state = try store.createState(fromImage: image.id, name: "persisted",
                                          cpuCount: 3, memorySizeBytes: 2_147_483_648)
        _ = try store.addExtraDisk(state.id, sizeBytes: 1_048_576)

        let reloaded = LibraryStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.image(withID: image.id)?.name, "Round Trip")
        XCTAssertEqual(reloaded.state(withID: state.id)?.cpuCount, 3)
        XCTAssertEqual(reloaded.state(withID: state.id)?.extraDisks.count, 1)
    }

    func testFreshStoreStartsEmpty() throws {
        XCTAssertEqual(store.library.images.count, 0)
        XCTAssertEqual(store.library.states.count, 0)
    }
}
