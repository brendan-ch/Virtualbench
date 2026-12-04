import XCTest

/// The provisioning record's persistence behaviors: writes survive a
/// reload, pre-provisioning catalogs still decode, and a fresh reset
/// discards the record along with the guest's writes.
@MainActor
final class ProvisioningRecordTests: LibraryStoreTestCase {
    func testRecordPersistsAndSurvivesReload() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                           cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let record = ProvisioningEntity(version: GuestProvisioningSteps.flavorVersion,
                                        completed: ["ssh-key", "sudo-drop-in"],
                                        failed: ["screen-sharing": "kickstart failed"])
        try store.recordProvisioning(state.id, record: record)

        XCTAssertEqual(store.state(withID: state.id)?.provisioning, record)

        let reloaded = LibraryStore(baseDirectory: baseDirectory)
        XCTAssertEqual(reloaded.state(withID: state.id)?.provisioning, record)
    }

    func testRecordThrowsForUnknownState() {
        XCTAssertThrowsError(try store.recordProvisioning(UUID(), record: ProvisioningEntity()))
    }

    func testLegacyCatalogWithoutProvisioningDecodes() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                           cpuCount: 2, memorySizeBytes: 4_294_967_296)
        XCTAssertNil(state.provisioning)
        XCTAssertNil(store.state(withID: state.id)?.provisioning)
    }

    func testResetToFreshClearsRecordEvenWithoutOverlay() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                           cpuCount: 2, memorySizeBytes: 4_294_967_296)
        try store.recordProvisioning(state.id,
                                      record: ProvisioningEntity(completed: ["ssh-key"]))

        try store.resetStateToFresh(state.id)

        XCTAssertNil(store.state(withID: state.id)?.provisioning)
    }
}
