import XCTest
@testable import VirtualizationMCP

@MainActor
final class EventLogServiceTests: XCTestCase {
    private let log = EventLogService.shared

    override func setUp() {
        super.setUp()
        log.clear()
    }

    func testDefaultLevelIsInfo() {
        log.log("Test", "plain event")
        XCTAssertEqual(log.entries.map(\.level), [.info])
        XCTAssertNil(log.entries.first?.stateID)
    }

    func testLevelAndStateIDAreStored() {
        let stateID = UUID()
        log.log("Test", "save failed", level: .error, stateID: stateID)
        XCTAssertEqual(log.entries.first?.level, .error)
        XCTAssertEqual(log.entries.first?.stateID, stateID)
    }

    func testRingBufferTrimsOldestEntries() {
        for index in 0..<(EventLogService.maximumEntries + 5) {
            log.log("Test", "entry \(index)")
        }
        XCTAssertEqual(log.entries.count, EventLogService.maximumEntries)
        XCTAssertEqual(log.entries.first?.message, "entry 5")
        XCTAssertEqual(log.entries.last?.message,
                       "entry \(EventLogService.maximumEntries + 4)")
    }

    func testEntriesFilterByLevel() {
        log.log("Test", "one", level: .info)
        log.log("Test", "two", level: .warning)
        log.log("Test", "three", level: .error)

        XCTAssertEqual(log.entries(level: .warning).map(\.message), ["two"])
        XCTAssertEqual(log.entries(level: .error).map(\.message), ["three"])
        XCTAssertEqual(Set(log.entries(level: nil).map(\.message)),
                       Set(["one", "two", "three"]))
    }

    func testEntriesFilterByComponentCaseInsensitively() {
        log.log("Virtualization", "vm event")
        log.log("MCP", "tool event")

        XCTAssertEqual(log.entries(component: "virtualization").map(\.message),
                       ["vm event"])
        XCTAssertEqual(log.entries(component: "MCP").map(\.message), ["tool event"])
    }

    func testEntriesFilterBySince() {
        let past = Date(timeIntervalSinceNow: -60)
        log.log("Test", "new")

        XCTAssertEqual(log.entries(since: past).map(\.message), ["new"])
    }

    func testEntriesLimitReturnsTail() {
        for index in 0..<10 {
            log.log("Test", "entry \(index)")
        }
        XCTAssertEqual(log.entries(limit: 3).map(\.message),
                       ["entry 7", "entry 8", "entry 9"])
        XCTAssertEqual(log.entries(limit: nil).count, 10)
    }

    func testRedactPasswordAssignments() {
        XCTAssertEqual(EventLogService.redact("password=hunter2 escaped"),
                       "password=<redacted> escaped")
        XCTAssertEqual(EventLogService.redact("Password: hunter2"),
                       "Password: <redacted>")
    }

    func testRedactBase64Blobs() {
        let blob = String(repeating: "QUJD", count: 20)
        XCTAssertEqual(EventLogService.redact("archive_base64=\(blob) end"),
                       "archive_base64=<redacted blob> end")
        XCTAssertEqual(EventLogService.redact("short text"),
                       "short text")
    }

    func testRedactionAppliesToStoredEntries() {
        log.log("Test", "password=secretstuff and a "
            + String(repeating: "QUJD", count: 20))
        let message = log.entries.first?.message ?? ""
        XCTAssertFalse(message.contains("secretstuff"))
        XCTAssertTrue(message.contains("<redacted>"))
        XCTAssertTrue(message.contains("<redacted blob>"))
    }
}
