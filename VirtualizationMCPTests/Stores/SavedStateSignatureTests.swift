import XCTest
@testable import VirtualizationMCP

/// A saved machine state is only valid on the exact overlay it was saved
/// with; these tests pin the catalog fingerprint that lets start tell a
/// restorable save from a stale one.
@MainActor
final class SavedStateSignatureTests: LibraryStoreTestCase {
    private func makeStateWithOverlay() throws -> VMStateEntity {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                           cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let overlay = store.stateDirectory(state.id).appendingPathComponent("overlay.asif")
        try Data("overlay-content".utf8).write(to: overlay)
        return state
    }

    func testSetSavedMachineStateRecordsMatchingSignature() throws {
        let state = try makeStateWithOverlay()

        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        XCTAssertEqual(store.state(withID: state.id)?.savedStateFileName, "saved.vzvmsave")
        XCTAssertNotNil(store.state(withID: state.id)?.savedStateDiskSignature)
        XCTAssertTrue(store.savedMachineStateMatchesOverlay(state.id))
    }

    func testSignatureSurvivesCatalogReload() throws {
        let state = try makeStateWithOverlay()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        let reloaded = LibraryStore(baseDirectory: baseDirectory)

        XCTAssertTrue(reloaded.savedMachineStateMatchesOverlay(state.id),
                      "the fingerprint must survive the JSON round trip exactly")
    }

    func testSaveWithoutOverlayIsNeverRestorable() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)

        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        XCTAssertNil(store.state(withID: state.id)?.savedStateDiskSignature)
        XCTAssertFalse(store.savedMachineStateMatchesOverlay(state.id))
    }

    func testOverlayGrowthInvalidatesSave() throws {
        let state = try makeStateWithOverlay()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        let overlay = store.stateDirectory(state.id).appendingPathComponent("overlay.asif")
        let handle = try FileHandle(forWritingTo: overlay)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more guest writes".utf8))

        XCTAssertFalse(store.savedMachineStateMatchesOverlay(state.id))
    }

    func testInPlaceOverlayRewriteInvalidatesSave() throws {
        let state = try makeStateWithOverlay()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        let overlay = store.stateDirectory(state.id).appendingPathComponent("overlay.asif")
        let sameSizeRewrite = Data("OVERLAY-CONTENT".utf8)
        XCTAssertEqual(sameSizeRewrite.count, "overlay-content".utf8.count)
        try sameSizeRewrite.write(to: overlay)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceReferenceDate: 1_000_000_000)],
            ofItemAtPath: overlay.path)

        XCTAssertFalse(store.savedMachineStateMatchesOverlay(state.id),
                       "a rewrite that keeps the size must still be caught by the timestamp")
    }

    func testDiscardSavedMachineStateClearsSignature() throws {
        let state = try makeStateWithOverlay()
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")

        store.discardSavedMachineState(stateID: state.id)

        XCTAssertNil(store.state(withID: state.id)?.savedStateFileName)
        XCTAssertNil(store.state(withID: state.id)?.savedStateDiskSignature)
        XCTAssertFalse(store.savedMachineStateMatchesOverlay(state.id))
    }
}
