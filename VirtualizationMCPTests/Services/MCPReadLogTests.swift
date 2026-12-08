import XCTest
@testable import VirtualizationMCP

@MainActor
final class MCPReadLogTests: LibraryStoreTestCase {
    private let log = EventLogService.shared

    private func makeService() -> MCPService {
        MCPService(library: store,
                   vmManager: VMManagerService(library: store),
                   exchange: ProjectExchangeService(store: store,
                                                    grants: GrantedAccessStore(baseDirectory: baseDirectory)))
    }

    private func call(_ tool: MCPTool,
                      _ arguments: [String: JSONValue] = [:]) async throws -> String {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string(tool.name),
                             "arguments": .object(arguments)])))
        let result = try XCTUnwrap(response?.result, "expected a result")
        guard case .object(let object) = result else {
            XCTFail("result is not an object")
            return ""
        }
        guard case .bool(false) = object["isError"] ?? .null else {
            XCTFail("result reports an error")
            return ""
        }
        guard case .array(let content) = object["content"] ?? .null,
              case .object(let first) = content.first ?? .null,
              case .string(let text) = first["text"] ?? .null else {
            XCTFail("content is not text")
            return ""
        }
        return text
    }

    override func setUp() async throws {
        try await super.setUp()
        log.clear()
    }

    func testReadLogReturnsEntriesWithISOFields() async throws {
        log.log("Virtualization", "boiled event", stateID: nil)

        let text = try await call(.readLog, ["component": .string("Virtualization")])
        let data = try XCTUnwrap(text.data(using: .utf8))
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(decoded.count, 1)
        let entry = try XCTUnwrap(decoded.first)
        XCTAssertEqual(entry["component"] as? String, "Virtualization")
        XCTAssertEqual(entry["level"] as? String, "info")
        XCTAssertEqual(entry["message"] as? String, "boiled event")
        let timestamp = try XCTUnwrap(entry["timestamp"] as? String)
        XCTAssertNotNil(ISO8601DateFormatter().date(from: timestamp))
    }

    func testReadLogFilterByLevelComponentAndLimit() async throws {
        log.log("Virtualization", "vm one", level: .info)
        log.log("Virtualization", "vm two", level: .error)
        log.log("MCP", "tool three", level: .error)

        let errors = try await call(.readLog, ["level": .string("error")])
        XCTAssertTrue(errors.contains("vm two"))
        XCTAssertTrue(errors.contains("tool three"))
        XCTAssertFalse(errors.contains("vm one"))

        let components = try await call(.readLog, ["component": .string("MCP")])
        XCTAssertTrue(components.contains("tool three"))
        XCTAssertFalse(components.contains("vm two"))

        let tail = try await call(.readLog,
                                  ["level": .string("error"), "limit": .number(1)])
        XCTAssertTrue(tail.contains("tool three"))
        XCTAssertFalse(tail.contains("vm two"))
        XCTAssertFalse(tail.contains("vm one"))
    }

    func testReadLogRejectsBadArguments() async throws {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string("read_log"),
                             "arguments": .object(["level": .string("loud")])])))
        let result = try XCTUnwrap(response?.result)
        guard case .object(let object) = result,
              case .bool(true) = object["isError"] ?? .null else {
            return XCTFail("expected an error result")
        }
        guard case .array(let content) = object["content"] ?? .null,
              case .object(let first) = content.first ?? .null,
              case .string(let text) = first["text"] ?? .null else {
            return XCTFail("error result has no text")
        }
        XCTAssertTrue(text.contains("level must be one of"))
    }

    func testReadLogIsAdvertisedAndToolCallsAreLogged() async throws {
        XCTAssertTrue(MCPTool.all.map(\.name).contains("read_log"))

        _ = try await call(.readLog, ["limit": .number(5)])

        let entries = log.entries(component: "MCP")
        XCTAssertTrue(entries.contains {
            $0.message.contains("Tool call: read_log(limit=5)")
        })
        XCTAssertTrue(entries.contains {
            $0.message.contains("Tool read_log completed")
        })
    }

    func testToolCallFailureIsLoggedAtErrorLevel() async throws {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string("stop_vm"),
                             "arguments": .object(["state_id": .string(UUID().uuidString)])])))
        let result = try XCTUnwrap(response?.result)
        guard case .object(let object) = result,
              case .bool(true) = object["isError"] ?? .null else {
            return XCTFail("expected an error result")
        }
        XCTAssertTrue(log.entries(level: .error).contains {
            $0.message.contains("Tool stop_vm failed")
        })
    }

    func testToolCallArgumentsAreSanitized() async throws {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string("ssh_run"),
                             "arguments": .object(["state_id": .string("not-a-uuid"),
                                                   "command": .string("echo hi"),
                                                   "password": .string("hunter2")])])))
        let result = try XCTUnwrap(response?.result)
        guard case .object(let object) = result,
              case .bool(true) = object["isError"] ?? .null else {
            return XCTFail("expected an error result")
        }
        let callEntry = try XCTUnwrap(log.entries.first {
            $0.message.contains("Tool call: ssh_run")
        })
        XCTAssertFalse(callEntry.message.contains("hunter2"))
        XCTAssertTrue(callEntry.message.contains("password=<redacted>"))
        XCTAssertTrue(callEntry.message.contains("command=echo hi"))
    }
}
