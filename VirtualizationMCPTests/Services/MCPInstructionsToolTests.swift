import XCTest
@testable import VirtualizationMCP

@MainActor
final class MCPInstructionsToolTests: LibraryStoreTestCase {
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

    func testInstructionsIsAdvertised() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("instructions"))
    }

    func testInstructionsRequiresNoArguments() {
        let tool = MCPTool.all.first { $0.name == "instructions" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        XCTAssertNil(object["required"])
    }

    func testInstructionsIncludeBackgroundSSHRule() async throws {
        let text = try await call(.instructions)
        XCTAssertTrue(text.lowercased().contains("background"),
                      "instructions must tell the agent to run SSH commands in the background")
    }

    func testInstructionsIncludeRootPassword() async throws {
        let text = try await call(.instructions)
        let password = try store.guestCredentials.password()
        XCTAssertTrue(text.contains(password),
                      "instructions must include the managed root password")
    }

    func testInstructionsDescribeGeneralUsage() async throws {
        let text = try await call(.instructions)
        for needle in ["start_vm", "list_states", "ssh_run", "attach_project",
                       "provisioning_status", "read_log"] {
            XCTAssertTrue(text.contains(needle), "instructions should mention \(needle)")
        }
    }
}
