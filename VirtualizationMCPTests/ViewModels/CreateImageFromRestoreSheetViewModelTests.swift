import XCTest
@testable import VirtualizationMCP

@MainActor
final class CreateImageFromRestoreSheetViewModelTests: LibraryStoreTestCase {
    func testResolvedNameFallsBackToFileName() {
        let model = CreateImageFromRestoreSheet.ViewModel(
            restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"),
            library: store)

        XCTAssertEqual(model.resolvedName, "InstallmacOS")

        model.name = "custom"
        XCTAssertEqual(model.resolvedName, "custom")
    }

    func testDiskBytesClamps() {
        XCTAssertEqual(CreateImageFromRestoreSheet.ViewModel.diskBytes(fromGiB: 1),
                       16 * 1_073_741_824)
        XCTAssertEqual(CreateImageFromRestoreSheet.ViewModel.diskBytes(fromGiB: 64),
                       64 * 1_073_741_824)
        XCTAssertEqual(CreateImageFromRestoreSheet.ViewModel.diskBytes(fromGiB: 1e12),
                       2048 * 1_073_741_824)
    }

    func testInstallSurfacesErrorAndResetsForGarbageImage() async {
        let model = CreateImageFromRestoreSheet.ViewModel(
            restoreImageURL: baseDirectory.appendingPathComponent("nope.ipsw"),
            library: store)
        model.name = "broken"

        let ok = await model.install()

        XCTAssertFalse(ok)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.installStarted)
        XCTAssertTrue(store.library.images.isEmpty)
        XCTAssertNil(store.activeInstall)
    }

    func testInstallBlockedWhileAnotherInstallRuns() async {
        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: nil, imageName: "macOS 27.2", fractionCompleted: 0.5, stage: "Downloading…"))
        let model = CreateImageFromRestoreSheet.ViewModel(
            restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"),
            library: store)

        let ok = await model.install()

        XCTAssertFalse(ok)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.installStarted)
    }

    func testMirrorsActiveInstall() {
        let model = CreateImageFromRestoreSheet.ViewModel(
            restoreImageURL: URL(fileURLWithPath: "/Users/demo/Downloads/InstallmacOS.ipsw"),
            library: store)
        XCTAssertNil(model.activeInstall)

        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: nil, imageName: "macOS 27.2", fractionCompleted: 0.42, stage: "Installing…"))
        XCTAssertEqual(model.activeInstall?.stage, "Installing…")
    }
}
