import XCTest

@MainActor
final class SSHKeyStoreTests: XCTestCase {
    private var baseDirectory: URL!

    override func setUp() async throws {
        baseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-sshkeys-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: baseDirectory)
        baseDirectory = nil
    }

    func testEnsureCreatesKeyPairAndMirrorsPublicKey() throws {
        let store = SSHKeyStore(baseDirectory: baseDirectory)
        let material = try store.ensureKeyMaterial(password: nil)

        XCTAssertTrue(FileManager.default.fileExists(atPath: material.privateKeyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: material.knownHostsURL.path))
        XCTAssertNil(material.askpassURL)

        let body = try store.publicKeyBody()
        XCTAssertTrue(body.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(body.contains("VirtualizationMCP"))

        let mirrored = baseDirectory
            .appendingPathComponent("Exchange/SSH/id_ed25519.pub")
        XCTAssertEqual(try String(contentsOf: mirrored, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), body)

        let attributes = try FileManager.default.attributesOfItem(
            atPath: material.privateKeyURL.path)
        XCTAssertEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o077, 0)
    }

    func testEnsureIsIdempotent() throws {
        let store = SSHKeyStore(baseDirectory: baseDirectory)
        let first = try store.publicKeyBody()
        let second = try store.publicKeyBody()
        XCTAssertEqual(first, second)
    }

    func testPasswordMaterializesAskpassScript() throws {
        let store = SSHKeyStore(baseDirectory: baseDirectory)
        let material = try store.ensureKeyMaterial(password: "hunter2")
        let url = try XCTUnwrap(material.askpassURL)
        let script = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(script.contains("VMCP_PASSWORD"))
        XCTAssertFalse(script.contains("hunter2"))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777, 0o700)
    }

    func testBundledAskpassDetectedNextToBundleExecutable() throws {
        let appDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-app-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: appDirectory,
                                                withIntermediateDirectories: true)
        let executable = appDirectory.appendingPathComponent("HostApp")
        FileManager.default.createFile(atPath: executable.path, contents: nil)
        XCTAssertNil(SSHKeyStore.bundledAskpassURL(executableURL: executable))

        let helper = appDirectory.appendingPathComponent("VMCPAskpass")
        FileManager.default.createFile(atPath: helper.path, contents: nil)
        XCTAssertEqual(SSHKeyStore.bundledAskpassURL(executableURL: executable), helper)
        XCTAssertNil(SSHKeyStore.bundledAskpassURL(executableURL: nil))
    }
}
