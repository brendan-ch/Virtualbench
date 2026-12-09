import XCTest

@MainActor
final class MCPAXToolTests: XCTestCase {
    private func makeService() throws -> (MCPService, LibraryStore, VMStateEntity) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-ax-\(UUID().uuidString)", isDirectory: true)
        let store = LibraryStore(baseDirectory: base)
        let source = base.appendingPathComponent("source.img")
        try LibraryStore.createRawDiskImage(at: source, sizeBytes: 1024)
        let image = try store.createImage(name: "img", diskSourceURL: source)
        let state = try store.createState(fromImage: image.id, name: "ax",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let manager = VMManagerService(library: store)
        let service = MCPService(library: store, vmManager: manager,
                                 exchange: ProjectExchangeService(store: store,
                                  grants: GrantedAccessStore(baseDirectory: base)))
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

    private func schema(for name: String) throws -> [String: JSONValue] {
        let tool = try XCTUnwrap(MCPTool.all.first { $0.name == name })
        return try XCTUnwrap(tool.inputSchema.objectValue)
    }

    private func properties(of schema: [String: JSONValue]) throws -> [String: JSONValue] {
        try XCTUnwrap(schema["properties"]?.objectValue)
    }

    func testToolsListIncludesUIToolsWithSchema() throws {
        let names = MCPTool.all.map { $0.name }
        XCTAssertTrue(names.contains("ui_elements"))
        XCTAssertTrue(names.contains("ui_press"))
        XCTAssertTrue(names.contains("ui_type"))

        let elements = try properties(of: schema(for: "ui_elements"))
        XCTAssertNotNil(elements["state_id"])
        XCTAssertNotNil(elements["process"])
        XCTAssertNotNil(elements["host"])
        XCTAssertNil(elements["title"])

        let press = try schema(for: "ui_press")
        let pressProperties = try XCTUnwrap(press["properties"]?.objectValue)
        XCTAssertNotNil(pressProperties["state_id"])
        XCTAssertNotNil(pressProperties["process"])
        XCTAssertNotNil(pressProperties["title"])
        XCTAssertEqual(pressProperties["role"]?.objectValue?["description"]?.stringValue?
            .contains("AXButton"), true)
        XCTAssertEqual(press["required"]?.arrayValue?.compactMap { $0.stringValue },
                       ["state_id", "process", "title"])

        let type = try schema(for: "ui_type")
        let typeProperties = try XCTUnwrap(type["properties"]?.objectValue)
        XCTAssertNotNil(typeProperties["text"])
        XCTAssertEqual(type["required"]?.arrayValue?.compactMap { $0.stringValue },
                       ["state_id", "process", "text"])
    }

    func testUIPressDescriptionMentionsProvisioningStatus() throws {
        let tool = try XCTUnwrap(MCPTool.all.first { $0.name == "ui_press" })
        XCTAssertTrue(tool.description.contains("ui_elements"), tool.description)
        XCTAssertTrue(tool.description.contains("provisioning_status"), tool.description)
        let elements = try XCTUnwrap(MCPTool.all.first { $0.name == "ui_elements" })
        XCTAssertTrue(elements.description.contains("provisioning_status"), elements.description)
        let type = try XCTUnwrap(MCPTool.all.first { $0.name == "ui_type" })
        XCTAssertTrue(type.description.contains("provisioning_status"), type.description)
    }

    func testEnsureHelperClauseMaterializesTheBinaryIntoTmp() {
        let clause = GuestAXCommands.ensureHelperCommand(base64: "QUJD")
        XCTAssertTrue(clause.hasPrefix("[ -x /tmp/vmcp-ax ] || {"), clause)
        XCTAssertTrue(clause.contains("printf '%s' 'QUJD' | base64 -d > /tmp/vmcp-ax"), clause)
        XCTAssertTrue(clause.contains("chmod 700 /tmp/vmcp-ax"), clause)
        XCTAssertTrue(clause.hasSuffix(";"), clause)
    }

    func testEnsureClausePrecedesTheProcessResolution() {
        let command = GuestAXCommands.command(
            base64: "QUJD",
            GuestAXCommands.uiElementsCommand(process: "Calculator"))
        let ensureRange = command.range(of: "[ -x /tmp/vmcp-ax ]")!
        let pgrepRange = command.range(of: "pgrep -f")!
        let helperRange = command.range(of: "/tmp/vmcp-ax dump $P")!
        XCTAssertTrue(ensureRange.lowerBound < pgrepRange.lowerBound)
        XCTAssertTrue(pgrepRange.lowerBound < helperRange.lowerBound)
    }

    func testUIElementsCommandResolvesProcessWithPgrep() {
        let command = GuestAXCommands.uiElementsCommand(process: "Calculator")
        XCTAssertTrue(command.contains("P=$(pgrep -f 'Calculator' | head -1)"), command)
        XCTAssertTrue(command.contains("[ -n \"$P\" ] ||"), command)
        XCTAssertTrue(command.contains("exit 3"), command)
        XCTAssertTrue(command.contains("echo \"process not running: Calculator\" >&2"), command)
        XCTAssertTrue(command.hasSuffix("/tmp/vmcp-ax dump $P"), command)
    }

    func testUIPressCommandSelectsTheMode() {
        let ax = GuestAXCommands.uiPressCommand(process: "Calculator",
                                                role: "AXButton", title: "1", mode: "ax")
        XCTAssertTrue(ax.contains("/tmp/vmcp-ax press $P 'AXButton' '1'"), ax)
        let click = GuestAXCommands.uiPressCommand(process: "Calculator",
                                                   role: "AXButton", title: "1", mode: "click")
        XCTAssertTrue(click.contains("/tmp/vmcp-ax press-click $P 'AXButton' '1'"), click)
        XCTAssertTrue(click.contains("pgrep -f 'Calculator'"), click)
    }

    func testUITypeCommandShellQuotesTheText() {
        let command = GuestAXCommands.uiTypeCommand(process: "TextEdit", text: "it's vmcp")
        XCTAssertTrue(command.contains("pgrep -f 'TextEdit'"), command)
        XCTAssertTrue(command.contains("/tmp/vmcp-ax type $P 'it'\\''s vmcp'"), command)
    }

    func testUIPressWithSpecializedRoleIsPassedThrough() {
        let command = GuestAXCommands.uiPressCommand(process: "Finder", role: "AXCheckBox",
                                                     title: "Sort By", mode: "ax")
        XCTAssertTrue(command.contains("press $P 'AXCheckBox' 'Sort By'"), command)
    }

    func testFailureDescriptionRoutesProcessNotFound() {
        let text = MCPService.axFailureDescription(exitCode: 3,
                                                   stderr: "process not running: Calculator")
        XCTAssertTrue(text.contains("process not found"), text)
        XCTAssertTrue(text.contains("Calculator"), text)
    }

    func testFailureDescriptionCarriesTheElementListing() {
        let stderr = "element not found: AXButton '9'\navailable: AXButton '1', AXButton '+'"
        let text = MCPService.axFailureDescription(exitCode: 4, stderr: stderr)
        XCTAssertTrue(text.contains("element not found"), text)
        XCTAssertTrue(text.contains("AXButton '1', AXButton '+'"), text)
    }

    func testFailureDescriptionAppendsTheAccessibilityHint() {
        let stderr = "AXWindows error -25204"
        let text = MCPService.axFailureDescription(exitCode: 1, stderr: stderr)
        XCTAssertTrue(text.contains("-25204"), text)
        XCTAssertTrue(text.contains("Accessibility grants"), text)
        XCTAssertTrue(text.contains("debug_recovery_boot"), text)
    }

    func testUIElementsOnUnknownStateReturnsToolError() async throws {
        let (service, _, _) = try makeService()
        let outcome = try await call(service, tool: "ui_elements", arguments: [
            "state_id": .string(UUID().uuidString),
            "process": .string("Calculator"),
        ])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("does not exist"), outcome.text)
    }

    func testUIToolsOnStoppedStateReturnToolError() async throws {
        let (service, _, state) = try makeService()
        for tool in ["ui_elements", "ui_press", "ui_type"] {
            var arguments: [String: JSONValue] = [
                "state_id": .string(state.id.uuidString),
                "process": .string("Calculator"),
            ]
            if tool == "ui_press" {
                arguments["title"] = .string("1")
            }
            if tool == "ui_type" {
                arguments["text"] = .string("vmcp")
            }
            let outcome = try await call(service, tool: tool, arguments: arguments)
            XCTAssertTrue(outcome.isError, tool)
            XCTAssertTrue(outcome.text.contains("not running"), "\(tool): \(outcome.text)")
        }
    }

    func testUIPressRejectsUnknownMode() async throws {
        let (service, _, state) = try makeService()
        let outcome = try await call(service, tool: "ui_press", arguments: [
            "state_id": .string(state.id.uuidString),
            "process": .string("Calculator"),
            "title": .string("1"),
            "mode": .string("teleport"),
        ])
        XCTAssertTrue(outcome.isError)
        XCTAssertTrue(outcome.text.contains("mode must be"), outcome.text)
    }
}
