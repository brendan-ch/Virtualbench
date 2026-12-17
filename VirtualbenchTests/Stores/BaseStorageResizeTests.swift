import XCTest

/// Verifies the base storage option: a state's boot disk capacity can be
/// adjusted while the VM is stopped, is grow-only (never below the base image
/// or the overlay's current size), and edits discard the saved machine state.
@MainActor
final class BaseStorageResizeTests: LibraryStoreTestCase {

    func testConfigureStateRecordsBaseStorageSize() throws {
        let state = try makeState()
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        XCTAssertEqual(store.state(withID: state.id)?.baseStorageSizeBytes,
                       128 * 1_048_576)
    }

    func testConfigureStateClearsBaseStorageSizeWhenNil() throws {
        let state = try makeState()
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: nil)
        XCTAssertNil(store.state(withID: state.id)?.baseStorageSizeBytes)
    }

    func testConfigureStateRejectsShrinkBelowBaseImage() throws {
        let state = try makeState()
        XCTAssertThrowsError(try store.configureState(
            state.id, cpuCount: 4, memorySizeBytes: 4_294_967_296, extraDisks: [],
            baseStorageSizeBytes: 32 * 1_048_576)) { error in
            guard case LibraryError.io = error as! LibraryError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertNil(store.state(withID: state.id)?.baseStorageSizeBytes)
    }

    func testConfigureStateRejectsShrinkBelowGrownOverlay() throws {
        let state = try makeState()
        try LibraryStore.createRawDiskImage(
            at: store.stateDirectory(state.id).appendingPathComponent("overlay.asif"),
            sizeBytes: 96 * 1_048_576)
        XCTAssertThrowsError(try store.configureState(
            state.id, cpuCount: 4, memorySizeBytes: 4_294_967_296, extraDisks: [],
            baseStorageSizeBytes: 80 * 1_048_576))
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        XCTAssertEqual(store.state(withID: state.id)?.baseStorageSizeBytes,
                       128 * 1_048_576)
    }

    func testConfigureStateBlockedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { [stateID = state.id] id in id == stateID }
        XCTAssertThrowsError(try store.configureState(
            state.id, cpuCount: 4, memorySizeBytes: 4_294_967_296, extraDisks: [],
            baseStorageSizeBytes: 128 * 1_048_576)) { error in
            XCTAssertEqual(error as? LibraryError, .stateRunning(state.id))
        }
        store.isStateRunning = { _ in false }
        XCTAssertNil(store.state(withID: state.id)?.baseStorageSizeBytes)
    }

    func testBaseStorageResizeDiscardsSavedState() throws {
        let state = try makeState()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        XCTAssertNil(store.state(withID: state.id)?.savedStateFileName)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stateDirectory(state.id)
                .appendingPathComponent("saved.vzvmsave").path))
    }

    func testBaseStorageBounds() throws {
        let state = try makeState()
        var bounds = try store.baseStorageBounds(for: state.id)
        XCTAssertEqual(bounds.currentBytes, 64 * 1_048_576)
        XCTAssertEqual(bounds.minimumBytes, 64 * 1_048_576)

        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        bounds = try store.baseStorageBounds(for: state.id)
        XCTAssertEqual(bounds.currentBytes, 128 * 1_048_576)
        XCTAssertEqual(bounds.minimumBytes, 64 * 1_048_576)

        try LibraryStore.createRawDiskImage(
            at: store.stateDirectory(state.id).appendingPathComponent("overlay.asif"),
            sizeBytes: 96 * 1_048_576)
        bounds = try store.baseStorageBounds(for: state.id)
        XCTAssertEqual(bounds.currentBytes, 128 * 1_048_576)
        XCTAssertEqual(bounds.minimumBytes, 96 * 1_048_576)
    }

    func testBaseStorageSizePersistsAcrossStoreInstances() throws {
        let state = try makeState()
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        let reloaded = LibraryStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.state(withID: state.id)?.baseStorageSizeBytes,
                       128 * 1_048_576)
    }

    func testDuplicateStateKeepsBaseStorageSize() throws {
        let state = try makeState()
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_048_576)
        let copy = try store.duplicateState(state.id)
        XCTAssertEqual(copy.baseStorageSizeBytes, 128 * 1_048_576)
    }

    private func makeState(name: String = "agent") throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: name,
                                     cpuCount: 4, memorySizeBytes: 4_294_967_296)
    }
}
