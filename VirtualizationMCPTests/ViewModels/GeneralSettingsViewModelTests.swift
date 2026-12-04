import XCTest
@testable import VirtualizationMCP

@MainActor
final class GeneralSettingsViewModelTests: XCTestCase {
    /// Read-only check only: setLaunchAtLogin would mutate the user's real
    /// login items, so only refresh()/initial mirroring is exercised.
    func testMirrorsLaunchItemStatusOnInitAndRefresh() {
        let launchItem = LaunchItemService()
        let model = GeneralSettingsView.ViewModel(launchItem: launchItem)

        XCTAssertEqual(model.isEnabled, launchItem.isEnabled)
        XCTAssertNil(model.errorMessage)

        model.refresh()

        XCTAssertEqual(model.isEnabled, launchItem.isEnabled)
        XCTAssertNil(model.errorMessage)
    }
}
