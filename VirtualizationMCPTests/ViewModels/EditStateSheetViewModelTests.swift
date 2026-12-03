import XCTest
@testable import VirtualizationMCP

@MainActor
final class EditStateSheetViewModelTests: LibraryStoreTestCase {
    private func makeState() throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: "edit-me",
                                     cpuCount: 2, memorySizeBytes: 2_147_483_648)
    }

    func testSaveUpdatesResourcesAndNotes() throws {
        let state = try makeState()
        let model = EditStateSheet.ViewModel(state: state, library: store)
        model.cpuCount = 999
        model.memoryGiB = 0.1
        model.notes = "updated"

        XCTAssertTrue(model.save())
        XCTAssertNil(model.saveErrorMessage)

        let saved = try XCTUnwrap(store.state(withID: state.id))
        XCTAssertEqual(saved.cpuCount, 64)
        XCTAssertEqual(saved.memorySizeBytes, 536_870_912)
        XCTAssertEqual(saved.notes, "updated")
    }

    func testSaveSurfacesErrorWhenStateWasDeleted() throws {
        let state = try makeState()
        let model = EditStateSheet.ViewModel(state: state, library: store)
        try store.deleteState(state.id)

        XCTAssertFalse(model.save())
        XCTAssertNotNil(model.saveErrorMessage)
    }

    func testDiskBytesClampsExtremes() {
        XCTAssertEqual(EditStateSheet.ViewModel.diskBytes(fromGiB: 0.01), 107_374_182)
        XCTAssertEqual(EditStateSheet.ViewModel.diskBytes(fromGiB: 32), 34_359_738_368)
        XCTAssertEqual(EditStateSheet.ViewModel.diskBytes(fromGiB: 1e12), 2_199_023_255_552)
    }

    func testAddAndRemoveDiskUpdateList() throws {
        let state = try makeState()
        let model = EditStateSheet.ViewModel(state: state, library: store)
        model.newDiskGiB = 0.05

        model.addDisk()
        XCTAssertNil(model.diskErrorMessage)
        XCTAssertEqual(model.disks.count, 1)
        XCTAssertEqual(model.disks.first?.sizeBytes, 107_374_182)
        XCTAssertEqual(try XCTUnwrap(store.state(withID: state.id)).extraDisks.count, 1)

        model.removeDisk(try XCTUnwrap(model.disks.first).id)
        XCTAssertTrue(model.disks.isEmpty)
        XCTAssertEqual(try XCTUnwrap(store.state(withID: state.id)).extraDisks.count, 0)
    }

    func testRemoveUnknownDiskSurfacesError() throws {
        let state = try makeState()
        let model = EditStateSheet.ViewModel(state: state, library: store)

        model.removeDisk(UUID())
        XCTAssertNotNil(model.diskErrorMessage)
    }

    func testHasSavedStateReflectsState() throws {
        let state = try makeState()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")
        let model = EditStateSheet.ViewModel(state: try XCTUnwrap(store.state(withID: state.id)),
                                             library: store)
        XCTAssertTrue(model.hasSavedState)

        let fresh = try makeState()
        XCTAssertFalse(EditStateSheet.ViewModel(state: fresh, library: store).hasSavedState)
    }
}
