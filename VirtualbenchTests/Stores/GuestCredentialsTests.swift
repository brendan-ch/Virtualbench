import XCTest

@MainActor
final class GuestCredentialsTests: XCTestCase {
    func testPasswordIsGeneratedOnceAndPersisted() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vmcp-creds-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = GuestCredentialsStore(baseDirectory: base)

        let first = try store.password()
        XCTAssertEqual(first.count, 28)
        XCTAssertEqual(first, first.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertFalse(first.contains("'"))
        XCTAssertEqual(first, first.filter { $0.isLetter || $0.isNumber })

        let reloaded = GuestCredentialsStore(baseDirectory: base)
        XCTAssertEqual(try reloaded.password(), first)

        let persisted = try String(contentsOf: base.appendingPathComponent("Guest/password"),
                                   encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(persisted, first)
    }

    func testGuestAccountConstants() {
        XCTAssertEqual(GuestCredentialsStore.guestUsername, "agent")
        XCTAssertFalse(GuestCredentialsStore.guestFullName.isEmpty)
    }
}
