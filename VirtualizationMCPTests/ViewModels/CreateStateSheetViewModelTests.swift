import XCTest
@testable import VirtualizationMCP

@MainActor
final class CreateStateSheetViewModelTests: LibraryStoreTestCase {
    func testCreatePersistsClampedResources() throws {
        let image = try makeImage()
        let model = CreateStateSheet.ViewModel(image: image, library: store)
        model.name = "clamped"
        model.cpuCount = 999
        model.memoryGiB = 0.01

        XCTAssertTrue(model.create())
        XCTAssertNil(model.errorMessage)

        let state = try XCTUnwrap(store.library.states.last)
        XCTAssertEqual(state.cpuCount, 64)
        XCTAssertEqual(state.memorySizeBytes, 536_870_912)
        XCTAssertEqual(state.imageID, image.id)
    }

    func testCreateSurfacesBlankNameError() throws {
        let image = try makeImage()
        let model = CreateStateSheet.ViewModel(image: image, library: store)
        model.name = "   "

        XCTAssertFalse(model.create())
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(store.library.states.isEmpty)
    }

    func testCreateSurfacesUnknownImageError() throws {
        let ghost = VMImageEntity(name: "ghost", diskFileName: "disk.img")
        let model = CreateStateSheet.ViewModel(image: ghost, library: store)
        model.name = "from nothing"

        XCTAssertFalse(model.create())
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(store.library.states.isEmpty)
    }

    func testMemoryBytesClampsExtremes() {
        XCTAssertEqual(CreateStateSheet.ViewModel.memoryBytes(fromGiB: -5), 536_870_912)
        XCTAssertEqual(CreateStateSheet.ViewModel.memoryBytes(fromGiB: 0.4), 536_870_912)
        XCTAssertEqual(CreateStateSheet.ViewModel.memoryBytes(fromGiB: 8), 8_589_934_592)
        XCTAssertEqual(CreateStateSheet.ViewModel.memoryBytes(fromGiB: 99999), 2_199_023_255_552)
        XCTAssertEqual(CreateStateSheet.ViewModel.memoryBytes(fromGiB: 1e30), 2_199_023_255_552)
    }
}
