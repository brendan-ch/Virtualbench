import XCTest

@MainActor
final class ScreenshotCaptureTests: XCTestCase {
    func testCaptureCommandQuotesTheGuestPath() {
        XCTAssertEqual(GuestScreenshot.captureCommand(
            guestPath: "/Volumes/vmex/Exchange/.vmcp-screenshots/abc.png"),
            "screencapture -x '/Volumes/vmex/Exchange/.vmcp-screenshots/abc.png'")
    }

    func testCaptureCommandEscapesSingleQuotes() {
        XCTAssertTrue(GuestScreenshot.captureCommand(guestPath: "/a b/x.png")
            .contains("'/a b/x.png'"))
    }

    func testDirectoryURLIsInsideTheExchangeRoot() {
        let exchange = URL(fileURLWithPath: "/base/Exchange", isDirectory: true)
        XCTAssertEqual(GuestScreenshot.directoryURL(inExchange: exchange).path,
                       "/base/Exchange/.vmcp-screenshots")
    }

    func testIsPlausiblePNGAcceptsTheSignature() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        XCTAssertTrue(GuestScreenshot.isPlausiblePNG(png))
    }

    func testIsPlausiblePNGRejectsNonPNGAndShortData() {
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00])))
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data([0x89, 0x50])))
        XCTAssertFalse(GuestScreenshot.isPlausiblePNG(Data()))
    }
}
