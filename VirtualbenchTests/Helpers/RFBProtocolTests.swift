import XCTest

/// The pure RFB wire-protocol pieces: VNC-DES key derivation, message byte
/// layout, handshake parsing, and pixel conversion.
@MainActor
final class RFBProtocolTests: XCTestCase {
    func testVersionStringIsRFB003008() {
        XCTAssertEqual(RFBProtocol.versionString, "RFB 003.008\n")
        XCTAssertEqual(RFBProtocol.versionString.utf8.count, 12)
    }

    func testReverseBitsFlipsBitOrder() {
        XCTAssertEqual(RFBProtocol.reverseBits(0b0000_0001), 0b1000_0000)
        XCTAssertEqual(RFBProtocol.reverseBits(0b0000_1111), 0b1111_0000)
        XCTAssertEqual(RFBProtocol.reverseBits(0b1010_0101), 0b1010_0101)
    }

    func testVNCKeyTruncatesAndZeroPadsToEightBytes() {
        XCTAssertEqual(RFBProtocol.vncDESKey(password: "12345678"),
                       "12345678".utf8.map { RFBProtocol.reverseBits($0) })
        XCTAssertEqual(RFBProtocol.vncDESKey(password: "1234567890"),
                       "12345678".utf8.map { RFBProtocol.reverseBits($0) })
        XCTAssertEqual(RFBProtocol.vncDESKey(password: "abc"),
                       "abc\0\0\0\0\0".utf8.map { RFBProtocol.reverseBits($0) })
    }

    func testChallengeResponseIsDeterministic16Bytes() throws {
        let challenge = Data((0..<16).map { UInt8(($0 &* 37) % 256) })
        let first = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: challenge, password: "hunter2a"))
        let second = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: challenge, password: "hunter2a"))
        XCTAssertEqual(first.count, 16)
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, challenge)

        let otherPassword = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: challenge, password: "hunter2b"))
        XCTAssertNotEqual(first, otherPassword)
    }

    func testDESAuthVariantsDeriveDistinctKeysAndRoundTrip() throws {
        let challenge = Data((0..<16).map { UInt8(($0 &* 41) % 256) })
        let spec = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: challenge, password: "enYoXYSH"))
        let rawKey = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: challenge, password: "enYoXYSH", variant: .rawKeyEncrypt))
        XCTAssertNotEqual(spec, rawKey)
        XCTAssertEqual(RFBProtocol.vncDESKey(password: "enYoXYSH", bitReversed: false),
                       Array("enYoXYSH".utf8))

        let roundTrip = try XCTUnwrap(RFBProtocol.challengeResponse(
            challenge: spec, password: "enYoXYSH", variant: .bitReversedDecrypt))
        XCTAssertEqual(roundTrip, challenge)
    }

    func testClientInitRequestsASharedSession() {
        XCTAssertEqual([UInt8](RFBProtocol.clientInit()), [1])
    }

    func testSetEncodingsRequestsOnlyRaw() {
        XCTAssertEqual([UInt8](RFBProtocol.setEncodingsRaw()),
                       [2, 0, 1, 0, 0, 0, 0])
    }

    func testFramebufferUpdateRequestCoversTheWholeScreen() {
        XCTAssertEqual([UInt8](RFBProtocol.framebufferUpdateRequest(width: 1920, height: 1200)),
                       [3, 0, 0, 0, 0, 0, 0x07, 0x80, 0x04, 0xB0])
    }

    func testParsePixelFormatReadsTheSixteenByteLayout() throws {
        var bytes: [UInt8] = [32, 24, 1, 1]
        bytes += [0, 255, 0, 255, 0, 255]
        bytes += [16, 8, 0, 0, 0, 0]
        let format = try XCTUnwrap(RFBProtocol.parsePixelFormat(Data(bytes)))
        XCTAssertEqual(format, RFBProtocol.PixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: true, trueColour: true,
            redMax: 255, greenMax: 255, blueMax: 255,
            redShift: 16, greenShift: 8, blueShift: 0))
        XCTAssertNil(RFBProtocol.parsePixelFormat(Data(bytes.prefix(15))))
    }

    func testParseServerInitReadsDimensionsAndNameLayout() throws {
        var bytes: [UInt8] = [0x07, 0x80, 0x04, 0xB0]
        bytes += [32, 24, 1, 1]
        bytes += [0, 255, 0, 255, 0, 255]
        bytes += [16, 8, 0, 0, 0, 0]
        bytes += [0, 0, 0, 9]
        let server = try XCTUnwrap(RFBProtocol.parseServerInit(Data(bytes)))
        XCTAssertEqual(server.width, 1920)
        XCTAssertEqual(server.height, 1200)
        XCTAssertEqual(server.format.redShift, 16)
        XCTAssertNil(RFBProtocol.parseServerInit(Data(bytes.prefix(20))))
    }

    func testRectCountAndHeaderParsing() throws {
        XCTAssertEqual(RFBProtocol.rectCount(inHeader: [0, 0, 1]), 1)
        XCTAssertNil(RFBProtocol.rectCount(inHeader: [0, 0]))
        let header: [UInt8] = [0, 10, 0, 20, 0x07, 0x80, 0x04, 0xB0, 0, 0, 0, 0]
        let rect = try XCTUnwrap(RFBProtocol.parseRectHeader(header))
        XCTAssertEqual(rect.x, 10)
        XCTAssertEqual(rect.y, 20)
        XCTAssertEqual(rect.width, 1920)
        XCTAssertEqual(rect.height, 1200)
        XCTAssertEqual(rect.encoding, 0)
        XCTAssertNil(RFBProtocol.parseRectHeader(Array(header.prefix(11))))
    }

    func testRGBAConversionDecodesBigEndianTrueColour() throws {
        let format = RFBProtocol.PixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: true, trueColour: true,
            redMax: 255, greenMax: 255, blueMax: 255,
            redShift: 16, greenShift: 8, blueShift: 0)
        let pixels = Data([
            0x00, 0xFF, 0x00, 0x00,
            0x00, 0x00, 0xFF, 0x00,
            0x00, 0x00, 0x00, 0xFF,
        ])
        let rect = RFBProtocol.Rect(x: 0, y: 0, width: 3, height: 1, pixels: pixels)
        let frame = try XCTUnwrap(RFBProtocol.rgbaFramebuffer(
            width: 3, height: 1, rects: [rect], format: format))
        XCTAssertEqual([UInt8](frame), [
            255, 0, 0, 255,
            0, 255, 0, 255,
            0, 0, 255, 255,
        ])
    }

    func testRGBAConversionPlacesRectsAndFillsGapsBlack() throws {
        let format = RFBProtocol.PixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: true, trueColour: true,
            redMax: 255, greenMax: 255, blueMax: 255,
            redShift: 16, greenShift: 8, blueShift: 0)
        let pixels = Data([0x00, 0xFF, 0xFF, 0xFF])
        let rect = RFBProtocol.Rect(x: 1, y: 0, width: 1, height: 1, pixels: pixels)
        let frame = try XCTUnwrap(RFBProtocol.rgbaFramebuffer(
            width: 2, height: 1, rects: [rect], format: format))
        XCTAssertEqual([UInt8](frame), [
            0, 0, 0, 255,
            255, 255, 255, 255,
        ])
    }

    func testRGBAConversionRejectsOutOfBoundsRects() {
        let format = RFBProtocol.PixelFormat(
            bitsPerPixel: 32, depth: 24, bigEndian: true, trueColour: true,
            redMax: 255, greenMax: 255, blueMax: 255,
            redShift: 16, greenShift: 8, blueShift: 0)
        let pixels = Data([0xFF, 0xFF, 0xFF, 0x00])
        let rect = RFBProtocol.Rect(x: 0, y: 0, width: 3, height: 1, pixels: pixels)
        XCTAssertNil(RFBProtocol.rgbaFramebuffer(width: 2, height: 1,
                                                 rects: [rect], format: format))
        XCTAssertNil(RFBProtocol.rgbaFramebuffer(
            width: 2, height: 1, rects: [rect],
            format: RFBProtocol.PixelFormat(
                bitsPerPixel: 32, depth: 24, bigEndian: true, trueColour: false,
                redMax: 0, greenMax: 0, blueMax: 0,
                redShift: 0, greenShift: 0, blueShift: 0)))
    }
}
