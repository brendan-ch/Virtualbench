import XCTest
@testable import VirtualizationMCP

/// The published run-state mirror: view models can only track run states
/// through `runStates`, because `controllers` never publishes on a
/// controller's transitions. Regression coverage for the menu bar and
/// manager showing "stopped" while a VM was running.
@MainActor
final class VMManagerRunStateTests: LibraryStoreTestCase {
    private var manager: VMManagerService!

    override func setUp() async throws {
        try await super.setUp()
        manager = VMManagerService(library: store)
    }

    override func tearDown() async throws {
        manager = nil
        try await super.tearDown()
    }

    private func makeTrackedController(stateID: UUID = UUID()) -> VMControllerService {
        let controller = VMControllerService(stateID: stateID, store: store, manager: manager)
        manager.trackRunState(of: controller, for: stateID)
        return controller
    }

    func testTrackMirrorsTheCurrentRunState() {
        let stateID = UUID()
        _ = makeTrackedController(stateID: stateID)
        XCTAssertEqual(manager.runStates[stateID], .idle)
    }

    func testTransitionsMirrorIntoThePublishedMap() {
        let stateID = UUID()
        let controller = makeTrackedController(stateID: stateID)

        controller.runState = .starting
        XCTAssertEqual(manager.runStates[stateID], .starting)
        controller.runState = .running
        XCTAssertEqual(manager.runStates[stateID], .running)
        controller.runState = .paused
        XCTAssertEqual(manager.runStates[stateID], .paused)
    }

    func testRetrackingReplacesTheMirrorForTheSameState() {
        let stateID = UUID()
        let first = makeTrackedController(stateID: stateID)
        first.runState = .running

        let second = makeTrackedController(stateID: stateID)
        second.runState = .starting

        XCTAssertEqual(manager.runStates[stateID], .starting)
    }

    func testControllerDidStopClearsTheMirror() {
        let stateID = UUID()
        let controller = makeTrackedController(stateID: stateID)
        controller.runState = .running

        manager.controllerDidStop(stateID: stateID)

        XCTAssertNil(manager.runStates[stateID])
        XCTAssertNil(manager.controllers[stateID])
    }
}
