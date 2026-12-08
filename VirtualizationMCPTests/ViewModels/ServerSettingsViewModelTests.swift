import Network
import XCTest
@testable import VirtualizationMCP

@MainActor
final class ServerSettingsViewModelTests: XCTestCase {
    var baseDirectory: URL!
    var store: LibraryStore!
    var settings: MCPServerSettingsStore!
    var server: MCPServerService!
    var model: ServerSettingsView.ViewModel!

    override func setUp() async throws {
        baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("server-settings-tests-\(UUID().uuidString)", isDirectory: true)
        store = LibraryStore(baseDirectory: baseDirectory)
        settings = MCPServerSettingsStore(
            defaults: UserDefaults(suiteName: "ServerSettingsViewModelTests-\(UUID().uuidString)")
                ?? .standard)
        settings.port = 0
        let exchange = ProjectExchangeService(store: store,
                                              grants: GrantedAccessStore(baseDirectory: baseDirectory))
        let manager = VMManagerService(library: store)
        server = MCPServerService(library: store, vmManager: manager,
                                  exchange: exchange, settings: settings)
        model = ServerSettingsView.ViewModel(server: server, settings: settings)
    }

    override func tearDown() async throws {
        model.stopServer()
        try? FileManager.default.removeItem(at: baseDirectory)
        baseDirectory = nil
        store = nil
        settings = nil
        server = nil
        model = nil
    }

    /// Listener state changes arrive asynchronously through Network.framework;
    /// poll briefly for the expected condition instead of sleeping blindly.
    private func waitFor(_ condition: () -> Bool,
                         timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func testCanApplyRequiresRunningServerOrNonZeroPort() {
        XCTAssertFalse(model.canApply)

        settings.port = 7717
        XCTAssertTrue(model.canApply)
    }

    func testStartBindsLoopbackAndMirrors() async {
        model.startServer()

        let running = await waitFor { model.isRunning }
        XCTAssertTrue(running)
        XCTAssertEqual(model.boundAddress, "127.0.0.1:0")
        XCTAssertNil(model.errorMessage)

        model.stopServer()
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.boundAddress)
    }

    func testApplyAndRestartRebinds() async {
        model.startServer()
        let running = await waitFor { model.isRunning }
        XCTAssertTrue(running)

        model.applyAndRestart()

        let rebound = await waitFor { model.isRunning }
        XCTAssertTrue(rebound)
        XCTAssertNil(model.errorMessage)
    }

    func testBindFailureSurfacesFailedAddress() async throws {
        // Low ports bind fine for unprivileged processes on modern macOS, so
        // force the failure with an address-in-use conflict instead. The
        // blocker mirrors the server's own loopback bind so the second bind
        // hits the exact same address. Stay below the ephemeral range so
        // lingering port-0 listeners from other tests cannot collide.
        let blockedPort = UInt16.random(in: 20000...45000)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: blockedPort)!)
        let blocker = try NWListener(using: parameters)
        blocker.newConnectionHandler = { connection in connection.cancel() }
        blocker.start(queue: .global())
        defer { blocker.cancel() }

        let blockerReady = await waitFor { blocker.state == .ready }
        XCTAssertTrue(blockerReady, "blocker never became ready: \(blocker.state)")

        settings.port = Int(blockedPort)
        model.startServer()

        // Bind failures are reported asynchronously by the listener, not
        // thrown by start(); they surface through the "failed" address.
        let failed = await waitFor { model.boundAddress?.hasPrefix("failed") == true }
        XCTAssertTrue(failed)
        XCTAssertFalse(model.isRunning)
    }
}
