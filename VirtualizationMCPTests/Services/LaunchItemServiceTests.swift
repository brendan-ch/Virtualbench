import ServiceManagement
import XCTest
@testable import VirtualizationMCP

@MainActor
final class LaunchItemServiceTests: XCTestCase {
    /// Read-only check only: register()/unregister() would mutate the
    /// user's real login items, so enable()/disable() are not exercised.
    func testIsEnabledMirrorsSystemStatus() {
        let service = LaunchItemService()
        XCTAssertEqual(service.isEnabled, SMAppService.mainApp.status == .enabled)
    }
}
