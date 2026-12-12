import XCTest
@testable import VirtualizationMCP

@MainActor
final class DuplicateStateTests: LibraryStoreTestCase {
    private func makeFullState() throws -> VMStateEntity {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "Xcode machine",
                                          cpuCount: 6, memorySizeBytes: 12_884_901_888)
        _ = try store.addExtraDisk(state.id, sizeBytes: 4_194_304)
        try "overlay-content".data(using: .utf8)!.write(
            to: store.stateDirectory(state.id).appendingPathComponent("overlay.asif"))
        try "aux-content".data(using: .utf8)!.write(
            to: store.stateDirectory(state.id).appendingPathComponent("AuxiliaryStorage.img"))
        try "identifier-content".data(using: .utf8)!.write(
            to: store.stateDirectory(state.id).appendingPathComponent("MachineIdentifier.data"))
        try "saved-content".data(using: .utf8)!.write(
            to: store.stateDirectory(state.id).appendingPathComponent("saved.vzvmsave"))
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")
        try store.beginSession(state.id, sessionID: "session-a")
        try store.recordProvisioning(state.id, record: ProvisioningEntity(
            version: 3, completed: ["ssh-key", "sudo"], failed: ["tcc-capture": "no SIP off"]))
        return store.state(withID: state.id)!
    }

    func testDuplicateClonesCatalogRecord() throws {
        let source = try makeFullState()

        let copy = try store.duplicateState(source.id)

        XCTAssertNotEqual(copy.id, source.id)
        XCTAssertEqual(copy.name, "Xcode machine copy")
        XCTAssertEqual(copy.imageID, source.imageID)
        XCTAssertEqual(copy.cpuCount, source.cpuCount)
        XCTAssertEqual(copy.memorySizeBytes, source.memorySizeBytes)
        XCTAssertEqual(copy.extraDisks, source.extraDisks)
        XCTAssertNil(copy.activeSessionID, "a duplicate never inherits the session lease")
        XCTAssertNotNil(store.state(withID: copy.id))
        XCTAssertEqual(store.library.states.count, 2)
    }

    func testDuplicateUsesCustomName() throws {
        let source = try makeFullState()
        let copy = try store.duplicateState(source.id, name: "  Backup  ")
        XCTAssertEqual(copy.name, "Backup")
    }

    func testDuplicateRejectsBlankName() throws {
        let source = try makeFullState()
        XCTAssertThrowsError(try store.duplicateState(source.id, name: "   ")) { error in
            XCTAssertEqual(error as? LibraryError, .invalidName)
        }
        XCTAssertEqual(store.library.states.count, 1)
    }

    func testDuplicateRejectsUnknownState() throws {
        let unknown = UUID()
        XCTAssertThrowsError(try store.duplicateState(unknown)) { error in
            XCTAssertEqual(error as? LibraryError, .stateNotFound(unknown))
        }
    }

    func testDuplicateBlockedWhileRunning() throws {
        let source = try makeFullState()
        store.isStateRunning = { [sourceID = source.id] id in id == sourceID }
        defer { store.isStateRunning = { _ in false } }

        XCTAssertThrowsError(try store.duplicateState(source.id)) { error in
            XCTAssertEqual(error as? LibraryError, .stateRunning(source.id))
        }
        XCTAssertEqual(store.library.states.count, 1)
    }

    func testDuplicateCopiesArtifacts() throws {
        let source = try makeFullState()

        let copy = try store.duplicateState(source.id)

        let copyDirectory = store.stateDirectory(copy.id)
        let sourceDirectory = store.stateDirectory(source.id)
        XCTAssertEqual(
            try Data(contentsOf: copyDirectory.appendingPathComponent("MachineIdentifier.data")),
            try Data(contentsOf: sourceDirectory.appendingPathComponent("MachineIdentifier.data")),
            "a duplicate keeps the source's machine identity")
        XCTAssertEqual(
            try Data(contentsOf: copyDirectory.appendingPathComponent("overlay.asif")),
            try Data(contentsOf: sourceDirectory.appendingPathComponent("overlay.asif")),
            "the guest's writes are the point of duplicating")
        XCTAssertEqual(
            try Data(contentsOf: copyDirectory.appendingPathComponent("AuxiliaryStorage.img")),
            try Data(contentsOf: sourceDirectory.appendingPathComponent("AuxiliaryStorage.img")))
        XCTAssertEqual(
            try Data(contentsOf: copyDirectory.appendingPathComponent("saved.vzvmsave")),
            try Data(contentsOf: sourceDirectory.appendingPathComponent("saved.vzvmsave")))
        let disk = try XCTUnwrap(copy.extraDisks.first)
        XCTAssertEqual(
            try Data(contentsOf: copyDirectory.appendingPathComponent(disk.fileName)),
            try Data(contentsOf: sourceDirectory.appendingPathComponent(disk.fileName)))
    }

    func testDuplicateKeepsSavedStateReferenceAndProvisioningRecord() throws {
        let source = try makeFullState()

        let copy = try store.duplicateState(source.id)

        XCTAssertEqual(copy.savedStateFileName, "saved.vzvmsave")
        XCTAssertEqual(copy.provisioning, source.provisioning)
    }

    func testDuplicateCarriesASaveThatStillMatchesItsOverlay() throws {
        let source = try makeFullState()

        let copy = try store.duplicateState(source.id)

        XCTAssertTrue(store.savedMachineStateMatchesOverlay(copy.id),
                      "the copied save must remain restorable on the copied overlay")
    }

    func testDuplicateWorksWithoutOverlayOrSavedState() throws {
        let image = try makeImage()
        let source = try store.createState(fromImage: image.id, name: "fresh",
                                           cpuCount: 2, memorySizeBytes: 2_147_483_648)

        let copy = try store.duplicateState(source.id)

        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stateDirectory(copy.id).appendingPathComponent("overlay.asif").path))
        XCTAssertNil(copy.savedStateFileName)
    }

    func testDuplicateFailsWithoutCatalogChangeOnMissingArtifact() throws {
        let image = try makeImage()
        let source = try store.createState(fromImage: image.id, name: "s",
                                           cpuCount: 2, memorySizeBytes: 2_147_483_648)
        _ = try store.addExtraDisk(source.id, sizeBytes: 1_048_576)
        try FileManager.default.removeItem(at: store.stateDirectory(source.id))

        XCTAssertThrowsError(try store.duplicateState(source.id))
        XCTAssertEqual(store.library.states.count, 1, "the catalog must not gain a broken copy")
    }

    func testDuplicateSurvivesRelaunch() throws {
        let source = try makeFullState()
        let copy = try store.duplicateState(source.id)

        let reloaded = LibraryStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.state(withID: copy.id)?.name, "Xcode machine copy")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: reloaded.stateDirectory(copy.id)
                .appendingPathComponent("MachineIdentifier.data").path))
    }
}
