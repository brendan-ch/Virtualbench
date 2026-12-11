import XCTest
@testable import VirtualizationMCP

@MainActor
final class MenuBarViewModelTests: LibraryStoreTestCase {
    private func makeModel() -> MenuBarContentView.ViewModel {
        let manager = VMManagerService(library: store)
        let exchange = ProjectExchangeService(store: store,
                                              grants: GrantedAccessStore(baseDirectory: baseDirectory))
        let settings = MCPServerSettingsStore(
            defaults: UserDefaults(suiteName: "MenuBarViewModelTests") ?? .standard)
        let server = MCPServerService(library: store, vmManager: manager,
                                      exchange: exchange, settings: settings)
        return MenuBarContentView.ViewModel(library: store, vmManager: manager, server: server)
    }

    func testMirrorsCatalogAndServerDefaults() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "menu-bar",
                                          cpuCount: 2, memorySizeBytes: 2_147_483_648)
        let model = makeModel()

        XCTAssertEqual(model.states.map(\.id), [state.id])
        XCTAssertEqual(model.imageName(for: state), "Test Image")

        try store.renameState(state.id, to: "Renamed")
        XCTAssertEqual(model.states.first?.name, "Renamed")

        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.boundAddress)
        XCTAssertEqual(model.serverStatusText, "MCP Server stopped")
        XCTAssertEqual(model.runState(for: state.id), .idle)
    }

    func testServerStatusTextVariants() {
        XCTAssertEqual(MenuBarContentView.ViewModel.serverStatusText(
            isRunning: true, boundAddress: "127.0.0.1:7717"),
            "MCP Server on 127.0.0.1:7717")
        XCTAssertEqual(MenuBarContentView.ViewModel.serverStatusText(
            isRunning: false, boundAddress: "failed to bind port"),
            "MCP Server failed to bind port")
        XCTAssertEqual(MenuBarContentView.ViewModel.serverStatusText(
            isRunning: false, boundAddress: nil),
            "MCP Server stopped")
    }

    func testRunStatesMirrorDrivesRowStatus() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "menu-bar",
                                          cpuCount: 2, memorySizeBytes: 2_147_483_648)
        let manager = VMManagerService(library: store)
        let exchange = ProjectExchangeService(store: store,
                                              grants: GrantedAccessStore(baseDirectory: baseDirectory))
        let settings = MCPServerSettingsStore(
            defaults: UserDefaults(suiteName: "MenuBarViewModelTests") ?? .standard)
        let server = MCPServerService(library: store, vmManager: manager,
                                      exchange: exchange, settings: settings)
        let model = MenuBarContentView.ViewModel(library: store, vmManager: manager,
                                                server: server)

        XCTAssertEqual(model.runState(for: state.id), .idle)

        manager.runStates[state.id] = .starting
        XCTAssertEqual(model.runState(for: state.id), .starting)

        manager.runStates[state.id] = .running
        XCTAssertEqual(model.runState(for: state.id), .running)
    }

    func testSubtitleVariants() {
        let base = VMStateEntity(name: "s", imageID: UUID(), cpuCount: 4,
                                 memorySizeBytes: 8_589_934_592,
                                 machineIdentifierData: Data([1]))
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .idle),
                        "macOS · 4 vCPU")
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .running),
                        "macOS · 4 vCPU · running")
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .starting),
                        "macOS · 4 vCPU · starting…")
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .paused),
                        "macOS · 4 vCPU · paused")
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .stopping),
                        "macOS · 4 vCPU · stopping…")
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: base, imageName: "macOS",
                                                              runState: .error("boom")),
                        "macOS · 4 vCPU · error: boom")

        var leased = base
        leased.activeSessionID = "sess"
        XCTAssertEqual(MenuBarContentView.ViewModel.subtitle(for: leased, imageName: "macOS",
                                                              runState: .running),
                        "macOS · 4 vCPU · running · session")
    }

    func testQuitBlockedWhileInstallActive() {
        store.setActiveInstallForPreview(LibraryStore.InstallStatus(
            imageID: nil, imageName: "macOS 27.2", fractionCompleted: 0.5, stage: "Installing…"))
        let model = makeModel()

        XCTAssertFalse(model.quitRequested())
        XCTAssertTrue(EventLogService.shared.entries.contains {
            $0.message.contains("Quit blocked")
        })
    }

    func testQuitAllowedWithoutInstall() {
        XCTAssertTrue(makeModel().quitRequested())
    }

    func testStartSurfacesErrorForUnknownState() async {
        let model = makeModel()
        let unknown = UUID()

        await model.start(unknown)

        XCTAssertTrue(EventLogService.shared.entries.contains {
            $0.message.contains(unknown.uuidString)
        })
    }

    func testRecoveryStartSurfacesErrorForUnknownState() async {
        let model = makeModel()
        let unknown = UUID()

        await model.start(unknown, recoveryBoot: true)

        XCTAssertTrue(EventLogService.shared.entries.contains {
            $0.message.contains(unknown.uuidString)
        })
    }

    func testSaveMachineStateSurfacesErrorForUnknownState() async {
        let model = makeModel()
        let unknown = UUID()

        await model.saveMachineState(unknown)

        XCTAssertTrue(EventLogService.shared.entries.contains {
            $0.message.contains(unknown.uuidString)
        })
    }
}
