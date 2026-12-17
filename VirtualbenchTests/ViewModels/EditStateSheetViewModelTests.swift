import XCTest
@testable import Virtualbench

@MainActor
final class EditStateSheetViewModelTests: LibraryStoreTestCase {
    func testSaveRecordsBaseStorageSize() throws {
        let state = try makeState()
        let model = EditStateSheet.ViewModel(state: state, library: store)
        model.baseStorageGiB = 0.2

        XCTAssertTrue(model.save())
        XCTAssertEqual(store.state(withID: state.id)?.baseStorageSizeBytes,
                       EditStateSheet.ViewModel.diskBytes(fromGiB: 0.2))
    }

    func testSaveSurfacesShrinkError() throws {
        let state = try makeState()
        try LibraryStore.createRawDiskImage(
            at: store.stateDirectory(state.id).appendingPathComponent("overlay.asif"),
            sizeBytes: 256 * 1_048_576)
        let model = EditStateSheet.ViewModel(state: state, library: store)
        model.baseStorageGiB = 0.05

        XCTAssertFalse(model.save())
        XCTAssertNotNil(model.saveErrorMessage)
        XCTAssertNil(store.state(withID: state.id)?.baseStorageSizeBytes)
    }

    func testInitializationReflectsRecordedBaseStorageSize() throws {
        let state = try makeState()
        try store.configureState(state.id, cpuCount: 4,
                                 memorySizeBytes: 4_294_967_296, extraDisks: [],
                                 baseStorageSizeBytes: 128 * 1_073_741_824)
        let model = EditStateSheet.ViewModel(state: try XCTUnwrap(store.state(withID: state.id)),
                                             library: store)
        XCTAssertEqual(model.baseStorageGiB, 128, accuracy: 0.001)
    }

    private func makeState(name: String = "agent") throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: name,
                                     cpuCount: 4, memorySizeBytes: 4_294_967_296)
    }
}
