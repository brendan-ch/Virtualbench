import XCTest
@testable import VirtualizationMCP

@MainActor
final class StatesSectionViewModelTests: LibraryStoreTestCase {
    private var manager: VMManagerService!

    override func setUp() async throws {
        try await super.setUp()
        manager = VMManagerService(library: store)
    }

    override func tearDown() async throws {
        manager = nil
        try await super.tearDown()
    }

    private func makeModel() -> StatesSectionView.ViewModel {
        StatesSectionView.ViewModel(library: store, vmManager: manager)
    }

    private func makeState() throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: "state",
                                     cpuCount: 2, memorySizeBytes: 2_147_483_648)
    }

    func testMirrorsCatalogAndDerivesRowValues() throws {
        let state = try makeState()
        let model = makeModel()

        XCTAssertEqual(model.states.map(\.id), [state.id])
        XCTAssertEqual(model.imageName(for: state), "Test Image")
        XCTAssertFalse(model.isRunning(state.id))

        try store.renameState(state.id, to: "Renamed")
        XCTAssertEqual(model.states.first?.name, "Renamed")
    }

    func testRunStateMirrorDrivesIsRunning() throws {
        let state = try makeState()
        let model = makeModel()

        XCTAssertFalse(model.isRunning(state.id))

        manager.runStates[state.id] = .running
        XCTAssertTrue(model.isRunning(state.id))

        manager.runStates[state.id] = .idle
        XCTAssertFalse(model.isRunning(state.id))
    }

    func testCreateAndEditSheetTargetsRoundTrip() throws {
        let image = try makeImage()
        let state = try makeState()
        let model = makeModel()

        model.beginCreate(from: image)
        XCTAssertEqual(model.createTarget?.id, image.id)
        model.cancelCreate()
        XCTAssertNil(model.createTarget)

        model.beginEdit(state)
        XCTAssertEqual(model.editTarget?.id, state.id)
        model.cancelEdit()
        XCTAssertNil(model.editTarget)
    }

    func testCommitRenameAppliesAndClearsTarget() throws {
        let state = try makeState()
        let model = makeModel()

        model.beginRename(state)
        XCTAssertEqual(model.renameText, "state")
        model.renameText = "Renamed"
        model.commitRename()

        XCTAssertNil(model.renameTarget)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(store.state(withID: state.id)?.name, "Renamed")
    }

    func testCommitRenameSurfacesBlankNameErrorAndClearsTarget() throws {
        let state = try makeState()
        let model = makeModel()

        model.beginRename(state)
        model.renameText = "   "
        model.commitRename()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.renameTarget)
        XCTAssertEqual(store.state(withID: state.id)?.name, "state")
    }

    func testCommitDeleteRemovesState() throws {
        let state = try makeState()
        let model = makeModel()

        model.beginDelete(state)
        model.commitDelete()

        XCTAssertNil(model.deleteTarget)
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(store.state(withID: state.id))
    }

    func testDuplicateAddsCopyToCatalog() throws {
        let state = try makeState()
        let model = makeModel()

        model.duplicate(state)

        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(store.library.states.count, 2)
        XCTAssertEqual(store.library.states.last?.name, "state copy")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.stateDirectory(store.library.states[1].id)
                .appendingPathComponent("MachineIdentifier.data").path))
    }

    func testDuplicateSurfacesError() throws {
        let state = try makeState()
        let model = makeModel()
        store.isStateRunning = { [stateID = state.id] id in id == stateID }

        model.duplicate(state)

        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(store.library.states.count, 1)
        store.isStateRunning = { _ in false }
    }

    func testCommitDeleteRefusedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { _ in true }
        let model = makeModel()

        model.beginDelete(state)
        model.commitDelete()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.deleteTarget)
        XCTAssertNotNil(store.state(withID: state.id))
    }

    func testCommitResetSucceedsWithoutOverlayAndClearsTarget() throws {
        let state = try makeState()
        let model = makeModel()

        model.beginReset(state)
        model.commitReset()

        XCTAssertNil(model.resetTarget)
        XCTAssertNil(model.errorMessage)
        XCTAssertNotNil(store.state(withID: state.id))
    }

    func testCommitResetRefusedWhileRunning() throws {
        let state = try makeState()
        store.isStateRunning = { _ in true }
        let model = makeModel()

        model.beginReset(state)
        model.commitReset()

        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(model.resetTarget)
        XCTAssertNotNil(store.state(withID: state.id))
    }

    func testStartSurfacesErrorForUnknownState() async {
        let model = makeModel()

        await model.start(UUID())

        XCTAssertNotNil(model.errorMessage)
    }

    func testStartRecoverySurfacesErrorForUnknownState() async {
        let model = makeModel()

        await model.startRecovery(UUID())

        XCTAssertNotNil(model.errorMessage)
    }
}
