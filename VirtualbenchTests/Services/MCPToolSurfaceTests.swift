import XCTest

@MainActor
final class MCPToolSurfaceTests: XCTestCase {
    func testSSHToolsAreAdvertised() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("ssh_run"))
        XCTAssertTrue(names.contains("ssh_info"))
    }

    func testSSHRunRequiresStateIDAndCommand() {
        let tool = MCPTool.all.first { $0.name == "ssh_run" }
        let schema = tool?.inputSchema
        guard case .object(let object) = schema else {
            return XCTFail("schema is not an object")
        }
        guard case .array(let required) = object["required"] ?? .null else {
            return XCTFail("required is not an array")
        }
        XCTAssertEqual(required, [.string("state_id"), .string("command")])
    }

    func testSSHInfoRequiresStateID() {
        let tool = MCPTool.all.first { $0.name == "ssh_info" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        guard case .array(let required) = object["required"] ?? .null else {
            return XCTFail("required is not an array")
        }
        XCTAssertEqual(required, [.string("state_id")])
    }

    func testVMIPIsAdvertised() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("vm_ip"))
    }

    func testVMIPRequiresStateID() {
        let tool = MCPTool.all.first { $0.name == "vm_ip" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        guard case .object(let properties) = object["properties"] ?? .null else {
            return XCTFail("properties is not an object")
        }
        guard case .object = properties["state_id"] ?? .null else {
            return XCTFail("state_id is not described")
        }
        guard case .array(let required) = object["required"] ?? .null else {
            return XCTFail("required is not an array")
        }
        XCTAssertEqual(required, [.string("state_id")])
    }

    func testProvisioningStatusIsAdvertised() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("provisioning_status"))
        let tool = MCPTool.all.first { $0.name == "provisioning_status" }
        XCTAssertTrue(tool?.description.contains("TCC capture grants") ?? false)
    }

    func testProvisioningStatusStateIDIsOptional() {
        let tool = MCPTool.all.first { $0.name == "provisioning_status" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        guard case .object(let properties) = object["properties"] ?? .null else {
            return XCTFail("properties is not an object")
        }
        guard case .object = properties["state_id"] ?? .null else {
            return XCTFail("state_id is not described")
        }
        XCTAssertNil(object["required"])
    }

    func testDebugRecoveryBootIsAdvertisedWithStateID() {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("debug_recovery_boot"))
        let tool = MCPTool.all.first { $0.name == "debug_recovery_boot" }
        guard case .object(let object) = tool?.inputSchema else {
            return XCTFail("schema is not an object")
        }
        guard case .object(let properties) = object["properties"] ?? .null else {
            return XCTFail("properties is not an object")
        }
        guard case .object = properties["state_id"] ?? .null else {
            return XCTFail("state_id is not described")
        }
        guard case .array(let required) = object["required"] ?? .null else {
            return XCTFail("required is not an array")
        }
        XCTAssertEqual(required, [.string("state_id")])
        XCTAssertTrue(tool?.description.contains("csrutil disable") ?? false)
        XCTAssertTrue(tool?.description.contains("SIP") ?? false)
    }
}
