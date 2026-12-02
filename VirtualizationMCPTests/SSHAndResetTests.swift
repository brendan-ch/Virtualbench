import XCTest

@MainActor
final class ResetToFreshTests: LibraryStoreTestCase {
    func testResetDeletesOverlayAndDiscardsSavedState() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        let overlay = store.stateDirectory(state.id).appendingPathComponent("overlay.asif")
        FileManager.default.createFile(atPath: overlay.path, contents: Data([0x01]))
        try store.setSavedMachineState(state.id, fileName: "saved.vzvmsave")
        FileManager.default.createFile(
            atPath: store.stateDirectory(state.id).appendingPathComponent("saved.vzvmsave").path,
            contents: Data([0x02]))

        try store.resetStateToFresh(state.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: overlay.path))
        XCTAssertNil(store.state(withID: state.id)?.savedStateFileName)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: store.stateDirectory(state.id)
                .appendingPathComponent("saved.vzvmsave").path))
    }

    func testResetRefusesWhileRunning() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        store.isStateRunning = { $0 == state.id }
        XCTAssertThrowsError(try store.resetStateToFresh(state.id)) { error in
            guard case LibraryError.stateRunning = error as! LibraryError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testResetUnknownStateThrows() throws {
        XCTAssertThrowsError(try store.resetStateToFresh(UUID()))
    }

    func testResetWithoutOverlayIsANoOp() throws {
        let image = try makeImage()
        let state = try store.createState(fromImage: image.id, name: "s",
                                          cpuCount: 2, memorySizeBytes: 4_294_967_296)
        try store.resetStateToFresh(state.id)
        XCTAssertNotNil(store.state(withID: state.id))
    }
}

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
}
