import XCTest
@testable import VirtualizationMCP

@MainActor
final class ImagesSectionViewModelTests: LibraryStoreTestCase {
    func testMirrorsCatalogAndInstallState() throws {
        let image = try makeImage()
        _ = try store.createState(fromImage: image.id, name: "uses-image",
                                  cpuCount: 2, memorySizeBytes: 2_147_483_648)
        let model = ImagesSectionView.ViewModel(library: store)

        XCTAssertEqual(model.images.map(\.id), [image.id])
        XCTAssertEqual(model.stateCount(for: image.id), 1)

        try store.renameImage(image.id, to: "Renamed")
        XCTAssertEqual(model.images.first?.name, "Renamed")

        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: nil, imageName: "macOS 27.2", fractionCompleted: 0.5, stage: "Downloading…"))
        XCTAssertEqual(model.activeInstall?.imageName, "macOS 27.2")
    }

    func testImportDiskImageCreatesImageFromURL() throws {
        let source = baseDirectory.appendingPathComponent("imported-base.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1_048_576)
        let model = ImagesSectionView.ViewModel(library: store)

        model.importDiskImage(from: source)

        XCTAssertEqual(model.images.count, 1)
        XCTAssertEqual(model.images.first?.name, "imported-base")
        XCTAssertNil(model.errorMessage)
    }

    func testImportDiskImageSurfacesErrorForMissingFile() throws {
        let model = ImagesSectionView.ViewModel(library: store)

        model.importDiskImage(from: baseDirectory.appendingPathComponent("missing.img"))

        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.images.isEmpty)
    }

    func testCommitRenameAppliesAndClearsTarget() throws {
        let image = try makeImage()
        let model = ImagesSectionView.ViewModel(library: store)

        model.beginRename(image)
        XCTAssertEqual(model.renameText, image.name)
        model.renameText = "Renamed"
        model.commitRename()

        XCTAssertNil(model.renameTarget)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try XCTUnwrap(store.image(withID: image.id)).name, "Renamed")
    }

    func testCommitRenameSurfacesBlankNameErrorAndClearsTarget() throws {
        let image = try makeImage()
        let model = ImagesSectionView.ViewModel(library: store)

        model.beginRename(image)
        model.renameText = "   "
        model.commitRename()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.renameTarget)
        XCTAssertEqual(store.image(withID: image.id)?.name, image.name)
    }

    func testCommitNotesAndDelete() throws {
        let image = try makeImage()
        let model = ImagesSectionView.ViewModel(library: store)

        model.beginNotes(image)
        model.notesText = "scratch"
        model.commitNotes()
        XCTAssertEqual(store.image(withID: image.id)?.notes, "scratch")

        model.beginDelete(image)
        model.commitDelete()
        XCTAssertNil(store.image(withID: image.id))
    }

    func testCommitDeleteRefusesWhenImageInUse() throws {
        let image = try makeImage()
        _ = try store.createState(fromImage: image.id, name: "uses-image",
                                  cpuCount: 2, memorySizeBytes: 2_147_483_648)
        let model = ImagesSectionView.ViewModel(library: store)

        model.beginDelete(image)
        model.commitDelete()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.deleteTarget)
        XCTAssertEqual(store.library.images.count, 1)
    }

    func testDownloadSurfacesErrorWhenInstallAlreadyActive() async throws {
        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: nil, imageName: "macOS 27.2", fractionCompleted: 0.5, stage: "Downloading…"))
        let model = ImagesSectionView.ViewModel(library: store)

        model.downloadLatestRestoreImage()
        await model.downloadTask?.value

        XCTAssertNotNil(model.errorMessage)
    }

    func testRestoreImagePresentationRoundTrip() {
        let model = ImagesSectionView.ViewModel(library: store)
        XCTAssertNil(model.restoreImageURL)

        let url = baseDirectory.appendingPathComponent("InstallMacOS.ipsw")
        model.presentRestoreImage(at: url)
        XCTAssertEqual(model.restoreImageURL, url)

        model.clearRestoreImage()
        XCTAssertNil(model.restoreImageURL)
    }

    func testIsCancellation() {
        XCTAssertTrue(ImagesSectionView.ViewModel.isCancellation(CancellationError()))
        XCTAssertTrue(ImagesSectionView.ViewModel.isCancellation(URLError(.cancelled)))
        XCTAssertFalse(ImagesSectionView.ViewModel.isCancellation(URLError(.badURL)))
        XCTAssertFalse(ImagesSectionView.ViewModel.isCancellation(LibraryError.invalidName))
    }
}
