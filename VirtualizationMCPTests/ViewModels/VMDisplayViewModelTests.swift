import XCTest
@testable import VirtualizationMCP

@MainActor
final class VMDisplayViewModelTests: LibraryStoreTestCase {
    private func makeModel(stateID: UUID) -> VMDisplayWindowView.ViewModel {
        VMDisplayWindowView.ViewModel(stateID: stateID,
                                       library: store,
                                       vmManager: VMManagerService(library: store))
    }

    private func makeState() throws -> VMStateEntity {
        let image = try makeImage()
        return try store.createState(fromImage: image.id, name: "displayed",
                                     cpuCount: 2, memorySizeBytes: 2_147_483_648)
    }

    func testWindowTitleUsesStateName() throws {
        let state = try makeState()
        let model = makeModel(stateID: state.id)

        XCTAssertEqual(model.title, "displayed \u{2014} VirtualizationMCP")

        try store.renameState(state.id, to: "Renamed")
        XCTAssertEqual(model.title, "Renamed \u{2014} VirtualizationMCP")
    }

    func testWindowTitleForUnknownState() {
        XCTAssertEqual(VMDisplayWindowView.ViewModel.windowTitle(stateName: nil),
                       "Unknown State \u{2014} VirtualizationMCP")
        XCTAssertEqual(VMDisplayWindowView.ViewModel.windowTitle(stateName: "agent"),
                       "agent \u{2014} VirtualizationMCP")
    }

    func testDisplayMachineNilWithoutRunningVM() {
        let model = makeModel(stateID: UUID())
        XCTAssertNil(model.displayMachine())
        XCTAssertFalse(model.hasDisplay)
    }

    func testMachineStoppedClosesAfterDelay() async {
        let model = makeModel(stateID: UUID())
        model.closeDelay = 0
        var dismissed = 0

        model.machineStopped { dismissed += 1 }
        await model.closeTask?.value

        XCTAssertEqual(dismissed, 1)
    }

    func testMachineRunningCancelsPendingClose() async {
        let model = makeModel(stateID: UUID())
        model.closeDelay = 60
        var dismissed = 0

        model.machineStopped { dismissed += 1 }
        let task = model.closeTask
        model.machineRunning()
        await task?.value

        XCTAssertEqual(dismissed, 0)
    }

    func testViewGoneCancelsPendingClose() async {
        let model = makeModel(stateID: UUID())
        model.closeDelay = 60
        var dismissed = 0

        model.machineStopped { dismissed += 1 }
        let task = model.closeTask
        model.viewGone()
        await task?.value

        XCTAssertEqual(dismissed, 0)
    }
}
