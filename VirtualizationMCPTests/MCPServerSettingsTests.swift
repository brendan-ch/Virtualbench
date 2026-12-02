import XCTest
@testable import VirtualizationMCP

final class MCPServerSettingsTests: XCTestCase {
    func testStoredPortWinsWithoutArgument() {
        let defaults = makeDefaults()
        XCTAssertEqual(MCPServerSettings(defaults: defaults).port,
                       MCPServerSettings.defaultPort)
        defaults.set(8000, forKey: MCPServerSettings.portKey)
        XCTAssertEqual(MCPServerSettings(defaults: defaults).port, 8000)
    }

    func testArgumentDomainOverridesStoredPort() {
        let defaults = makeDefaults()
        defaults.set(8000, forKey: MCPServerSettings.portKey)
        defaults.setVolatileDomain([MCPServerSettings.portKey: 9001],
                                   forName: UserDefaults.argumentDomain)
        XCTAssertEqual(MCPServerSettings(defaults: defaults).port, 9001)
    }

    func testNonNumericArgumentFallsBackToDefaultPort() {
        let defaults = makeDefaults()
        defaults.set(8000, forKey: MCPServerSettings.portKey)
        defaults.setVolatileDomain([MCPServerSettings.portKey: "not-a-number"],
                                   forName: UserDefaults.argumentDomain)
        XCTAssertEqual(MCPServerSettings(defaults: defaults).port,
                       MCPServerSettings.defaultPort)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "MCPServerSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.setVolatileDomain([:], forName: UserDefaults.argumentDomain)
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
