import XCTest
@testable import VirtualizationMCP

/// The `vm_ip` tool's argument and state guards. The resolution success
/// path needs a running VM and is covered by dogfooding, not unit tests;
/// the lease-matching and probe machinery itself is covered by
/// GuestSSHTests and GuestSSHProbeTests.
@MainActor
final class MCPVMIPTests: LibraryStoreTestCase {

    private func makeService() -> MCPService {
        MCPService(library: store,
                   vmManager: VMManagerService(library: store),
                   exchange: ProjectExchangeService(store: store,
                                                    grants: GrantedAccessStore(baseDirectory: baseDirectory)))
    }

    /// Calls vm_ip over tools/call and returns (isError, text).
    private func callVMIP(_ arguments: [String: JSONValue]) async throws -> (Bool, String) {
        let response = await makeService().handle(request: JSONRPCRequest(
            jsonrpc: "2.0", id: .string("1"), method: "tools/call",
            params: .object(["name": .string("vm_ip"),
                             "arguments": .object(arguments)])))
        let result = try XCTUnwrap(response?.result, "expected a result")
        guard case .object(let object) = result else {
            XCTFail("result is not an object")
            return (true, "")
        }
        var isError = false
        if case .bool(true) = object["isError"] ?? .null { isError = true }
        guard case .array(let content) = object["content"] ?? .null,
              case .object(let first) = content.first ?? .null,
              case .string(let text) = first["text"] ?? .null else {
            XCTFail("content is not text")
            return (true, "")
        }
        return (isError, text)
    }

    func testVMIPRejectsInvalidStateID() async throws {
        let (isError, text) = try await callVMIP(["state_id": .string("not-a-uuid")])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("state_id must be a valid UUID"))
    }

    func testVMIPRejectsUnknownState() async throws {
        let (isError, text) = try await callVMIP(["state_id": .string(UUID().uuidString)])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("does not exist"))
    }

    func testVMIPRequiresARunningState() async throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id,
                                          name: "Idle",
                                          cpuCount: 2,
                                          memorySizeBytes: 1 << 30)

        let (isError, text) = try await callVMIP(["state_id": .string(state.id.uuidString)])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("the VM is not running; call start_vm first"))
    }
}
