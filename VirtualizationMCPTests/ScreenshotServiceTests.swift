import XCTest

@MainActor
final class ScreenshotCaptureTests: XCTestCase {
    func testCaptureCommandQuotesTheGuestPath() {
        XCTAssertEqual(GuestScreenshot.captureCommand(
            guestPath: "/Volumes/vmex/Exchange/.vmcp-screenshots/abc.png"),
            "screencapture -x '/Volumes/vmex/Exchange/.vmcp-screenshots/abc.png'")
    }

    func testCaptureCommandEscapesSingleQuotes() {
        XCTAssertTrue(GuestScreenshot.captureCommand(guestPath: "/a b/x.png")
            .contains("'/a b/x.png'"))
    }

    func testDirectoryURLIsInsideTheExchangeRoot() {
        let exchange = URL(fileURLWithPath: "/base/Exchange", isDirectory: true)
        XCTAssertEqual(GuestScreenshot.directoryURL(inExchange: exchange).path,
                       "/base/Exchange/.vmcp-screenshots")
    }

    func testIsPlausiblePNGAcceptsTheSignature() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        XCTAssertTrue(GuestScreenshot.isPlausiblePNG(png))
    }

    func testIsPlausiblePNGRejectsNonPNGAndShortData() {
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00])))
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data([0x89, 0x50])))
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data()))
    }
}

@MainActor
final class ScreenshotServiceTests: XCTestCase {
    private func makeService() throws -> (MCPService, LibraryStore, VMStateEntity) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-shot-\(UUID().uuidString)", isDirectory: true)
        let store = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("source.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1024)
        let image = try store.createImage(name: "img", diskSourceURL: source)
        let state = try store.createState(fromImage: image.id, name: "shot",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let manager = VMManagerService(library: store)
        let service = MCPService(library: store, vmManager: manager,
                                 exchange: ProjectExchangeService(store: store))
        return (service, store, state)
    }

    private func call(_ service: MCPService, tool: String,
                      arguments: [String: JSONValue]) async throws -> (isError: Bool, text: String) {
        let request = JSONRPCRequest(jsonrpc: "2.0", id: .number(1), method: "tools/call",
                                     params: .object(["name": .string(tool),
                                                      "arguments": .object(arguments)]))
        let maybeResponse = await service.handle(request: request)
        let response = try XCTUnwrap(maybeResponse)
        let result = try XCTUnwrap(response.result?.objectValue)
        let isError = result["isError"]?.boolValue ?? false
        let content = try XCTUnwrap(result["content"]?.arrayValue ?? [])
        let text = content.compactMap { item -> String? in
            item.objectValue?["text"]?.stringValue
        }.joined(separator: "\n")
        return (isError, text)
    }

    func testToolsListIncludesScreenshotWithSchema() throws {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("screenshot"))
        let tool = try XCTUnwrap(MCPTool.all.first { $0.name == "screenshot" })
        let schema = tool.inputSchema.objectValue
        let properties = try XCTUnwrap(schema?["properties"]?.objectValue)
        XCTAssertNotNil(properties["state_id"])
        XCTAssertNotNil(properties["elevated"])
        XCTAssertEqual(tool.inputSchema.objectValue?["required"]?.arrayValue?
            .compactMap { $0.stringValue }, ["state_id"])
    }

    func testScreenshotOnUnknownStateReturnsToolError() async throws {
        let (service, _, _) = try makeService()
        let outcome = try await call(service, tool: "screenshot", arguments: [
            "state_id": .string(UUID().uuidString),
        ])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("does not exist"), outcome.text)
    }

    func testScreenshotOnStoppedStateReturnsToolError() async throws {
        let (service, _, state) = try makeService()
        let outcome = try await call(service, tool: "screenshot", arguments: [
            "state_id": .string(state.id.uuidString),
        ])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("not running"), outcome.text)
    }
}
