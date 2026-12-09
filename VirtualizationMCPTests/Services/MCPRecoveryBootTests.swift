import XCTest

/// The debug_recovery_boot tool: MCP surface behavior that needs no live
/// VM — the recovery boot itself is verified live, not in unit tests.
@MainActor
final class MCPRecoveryBootTests: XCTestCase {
    private func makeService() throws -> (MCPService, VMStateEntity) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-recovery-\(UUID().uuidString)", isDirectory: true)
        let store = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("source.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1024)
        let image = try store.createImage(name: "img", diskSourceURL: source)
        let state = try store.createState(fromImage: image.id, name: "recovery",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let manager = VMManagerService(library: store)
        let service = MCPService(library: store, vmManager: manager,
                                 exchange: ProjectExchangeService(store: store,
                                  grants: GrantedAccessStore(baseDirectory: base)))
        return (service, state)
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

    func testDebugRecoveryBootOnUnknownStateReturnsToolError() async throws {
        let (service, _) = try makeService()
        let outcome = try await call(service, tool: "debug_recovery_boot", arguments: [
            "state_id": .string(UUID().uuidString),
        ])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("does not exist"), outcome.text)
    }

    func testDebugRecoveryBootOnMissingStateIDReturnsToolError() async throws {
        let (service, _) = try makeService()
        let outcome = try await call(service, tool: "debug_recovery_boot", arguments: [:])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("state_id must be a valid UUID"), outcome.text)
    }
}
