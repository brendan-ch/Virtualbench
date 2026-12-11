import XCTest
@testable import VirtualizationMCP

@MainActor
final class MCPStateManagementTests: LibraryStoreTestCase {
    private func makeService() -> MCPService {
        MCPService(library: store,
                   vmManager: VMManagerService(library: store),
                   exchange: ProjectExchangeService(store: store,
                                                    grants: GrantedAccessStore(baseDirectory: baseDirectory)))
    }

    /// Calls a tool and returns the text content plus whether the call
    /// reported an error to the agent.
    private func call(_ tool: MCPTool,
                      _ arguments: [String: JSONValue] = [:]) async throws -> (text: String, isError: Bool) {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string(tool.name),
                             "arguments": .object(arguments)])))
        let result = try XCTUnwrap(response?.result, "expected a result")
        guard case .object(let object) = result else {
            XCTFail("result is not an object")
            return ("", true)
        }
        guard case .bool(let isError) = object["isError"] ?? .null else {
            XCTFail("result has no isError flag")
            return ("", true)
        }
        guard case .array(let content) = object["content"] ?? .null,
              case .object(let first) = content.first ?? .null,
              case .string(let text) = first["text"] ?? .null else {
            XCTFail("content is not text")
            return ("", isError)
        }
        return (text, isError)
    }

    private func makeImage() throws -> VMImageEntity {
        let source = baseDirectory.appendingPathComponent("source-\(UUID().uuidString).img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 64 * 1_048_576)
        return try store.createImage(name: "Test Image", diskSourceURL: source)
    }

    func testStateManagementToolsAreAdvertised() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("create_state"))
        XCTAssertTrue(names.contains("edit_state"))
        XCTAssertTrue(names.contains("duplicate_state"))
        XCTAssertTrue(names.contains("delete_state"))
    }

    func testCreateStateRequiresImageIDAndName() {
        let tool = MCPTool.all.first { $0.name == "create_state" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        guard case .array(let required) = object["required"] ?? .null else {
            return XCTFail("required is not an array")
        }
        XCTAssertEqual(required, [.string("image_id"), .string("name")])
    }

    func testCreateStateCreatesFromImageWithDefaults() async throws {
        let image = try makeImage()

        let (text, isError) = try await call(.createState, [
            "image_id": .string(image.id.uuidString),
            "name": .string("agent-box"),
        ])
        XCTAssertFalse(isError)

        XCTAssertEqual(store.library.states.count, 1)
        let state = try XCTUnwrap(store.library.states.first)
        XCTAssertEqual(state.name, "agent-box")
        XCTAssertEqual(state.cpuCount, 4)
        XCTAssertEqual(state.memorySizeBytes, 8 * 1_073_741_824)
        XCTAssertTrue(text.contains(state.id.uuidString))
    }

    func testCreateStateWithCustomResources() async throws {
        let image = try makeImage()

        _ = try await call(.createState, [
            "image_id": .string(image.id.uuidString),
            "name": .string("big"),
            "cpu_count": .number(2),
            "memory_gib": .number(16),
        ])

        let state = try XCTUnwrap(store.library.states.first)
        XCTAssertEqual(state.cpuCount, 2)
        XCTAssertEqual(state.memorySizeBytes, 16 * 1_073_741_824)
    }

    func testCreateStateReportsUnknownImage() async throws {
        let (text, isError) = try await call(.createState, [
            "image_id": .string(UUID().uuidString),
            "name": .string("x"),
        ])
        XCTAssertTrue(isError)
        XCTAssertFalse(text.isEmpty)
        XCTAssertEqual(store.library.states.count, 0)
    }

    func testEditStateRenamesAndSetsNotes() async throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "old",
                                          cpuCount: 2, memorySizeBytes: 2_147_483_648)

        let (_, isError) = try await call(.editState, [
            "state_id": .string(state.id.uuidString),
            "name": .string("new-name"),
            "notes": .string("keep for safekeeping"),
        ])
        XCTAssertFalse(isError)

        let updated = try XCTUnwrap(store.state(withID: state.id))
        XCTAssertEqual(updated.name, "new-name")
        XCTAssertEqual(updated.notes, "keep for safekeeping")
    }

    func testDuplicateStateDuplicatesViaTool() async throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "base",
                                          cpuCount: 2, memorySizeBytes: 2_147_483_648)

        let (_, isError) = try await call(.duplicateState, [
            "state_id": .string(state.id.uuidString),
        ])
        XCTAssertFalse(isError)

        XCTAssertEqual(store.library.states.count, 2)
        XCTAssertEqual(store.library.states.last?.name, "base copy")
    }

    func testDeleteStateRemovesState() async throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "doomed",
                                          cpuCount: 2, memorySizeBytes: 2_147_483_648)

        let (_, isError) = try await call(.deleteState, [
            "state_id": .string(state.id.uuidString),
        ])
        XCTAssertFalse(isError)
        XCTAssertNil(store.state(withID: state.id))
    }

    func testDeleteStateReportsUnknownState() async throws {
        let (text, isError) = try await call(.deleteState, [
            "state_id": .string(UUID().uuidString),
        ])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("does not exist"))
    }
}
