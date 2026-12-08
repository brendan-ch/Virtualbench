import CommonCrypto
import Foundation

/// The RFB (VNC) wire-protocol pieces the host-side capture needs:
/// handshake byte sequences, the legacy-VNC DES challenge response,
/// pixel-format parsing, and framebuffer-to-RGBA conversion. Pure
/// functions; the network service drives them in order.
nonisolated enum RFBProtocol {
    static let versionString = "RFB 003.008\n"

    // MARK: - Security

    /// The legacy-VNC auth derivation for the DES exchange. The RFB spec
    /// form comes first; the remaining variants cover servers whose
    /// implementation deviates — macOS 27's screensharing daemon rejects
    /// the spec-correct response while still offering legacy VNC.
    nonisolated enum DESAuthVariant: CaseIterable {
        case specBitReversedEncrypt
        case rawKeyEncrypt
        case bitReversedDecrypt
        case rawKeyDecrypt

        var keyUsesBitReversal: Bool {
            switch self {
            case .specBitReversedEncrypt, .bitReversedDecrypt: return true
            case .rawKeyEncrypt, .rawKeyDecrypt: return false
            }
        }

        var decrypts: Bool {
            switch self {
            case .bitReversedDecrypt, .rawKeyDecrypt: return true
            case .specBitReversedEncrypt, .rawKeyEncrypt: return false
            }
        }

        var name: String {
            switch self {
            case .specBitReversedEncrypt: return "spec-bit-reversed-encrypt"
            case .rawKeyEncrypt: return "raw-key-encrypt"
            case .bitReversedDecrypt: return "bit-reversed-decrypt"
            case .rawKeyDecrypt: return "raw-key-decrypt"
            }
        }
    }

    /// The legacy-VNC key: the password's first 8 bytes, zero-padded, each
    /// byte bit-reversed per the RFB spec's key-reading order.
    nonisolated static func vncDESKey(password: String, bitReversed: Bool = true) -> [UInt8] {
        var bytes = Array(password.utf8.prefix(8))
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 8 - bytes.count))
        return bitReversed ? bytes.map(reverseBits) : bytes
    }

    /// The 16-byte challenge passed through DES in ECB mode under the VNC key.
    nonisolated static func challengeResponse(challenge: Data,
                                              password: String,
                                              variant: DESAuthVariant = .specBitReversedEncrypt) -> Data? {
        let key = vncDESKey(password: password, bitReversed: variant.keyUsesBitReversal)
        let plain = [UInt8](challenge)
        guard plain.count % 8 == 0 else { return nil }
        var out = [UInt8](repeating: 0, count: plain.count)
        var moved = 0
        let operation = variant.decrypts ? CCOperation(kCCDecrypt) : CCOperation(kCCEncrypt)
        let status = CCCrypt(operation, CCAlgorithm(kCCAlgorithmDES), 0,
                             key, kCCKeySizeDES,
                             nil,
                             plain, plain.count,
                             &out, out.count, &moved)
        guard status == kCCSuccess, moved == plain.count else { return nil }
        return Data(out)
    }

    nonisolated static func reverseBits(_ byte: UInt8) -> UInt8 {
        var value = byte
        var reversed: UInt8 = 0
        for _ in 0..<8 {
            reversed = (reversed << 1) | (value & 1)
            value >>= 1
        }
        return reversed
    }

    // MARK: - Apple Screen Sharing (security type 30)

    /// The generator, key length, prime, and server public key the guest's
    /// Screen Sharing sends after security type 30 is selected: a 4-byte
    /// header (u16 generator, u16 key length) and 2·keyLength bytes.
    nonisolated static func parseAppleDHParameters(header: Data, body: Data)
        -> (generator: Int, keyLength: Int, prime: [UInt8], serverKey: [UInt8])? {
        guard header.count == 4, body.count >= 4 else { return nil }
        let generator = Int(header[header.startIndex]) << 8 | Int(header[header.startIndex + 1])
        let keyLength = Int(header[header.startIndex + 2]) << 8 | Int(header[header.startIndex + 3])
        guard keyLength > 0, keyLength <= 1024, body.count == 2 * keyLength else { return nil }
        return (generator, keyLength,
                [UInt8](body.prefix(keyLength)),
                [UInt8](body.suffix(keyLength)))
    }

    /// The client's answer to Apple's Diffie-Hellman login: a 128-byte
    /// credentials block — the account name and password, each NUL-terminated
    /// in its own 64-byte half over random fill, AES-128-ECB encrypted under
    /// MD5 of the shared secret — followed by the client's public key. Both
    /// the shared secret and the public key are left-padded to `keyLength`
    /// bytes. Fully deterministic given the private exponent and fill, so the
    /// exchange can be replayed in tests.
    nonisolated static func appleDHAnswer(generator: Int,
                                          keyLength: Int,
                                          prime: [UInt8],
                                          serverKey: [UInt8],
                                          user: String,
                                          password: String,
                                          privateKeyBytes: [UInt8],
                                          credentialFill: [UInt8]) -> Data? {
        guard prime.count == keyLength, serverKey.count == keyLength,
              !privateKeyBytes.isEmpty, credentialFill.count == 128,
              user.utf8.count < 64, password.utf8.count < 64 else { return nil }
        let modulus = BigUInt.limbs(fromBigEndian: prime)
        guard BigUInt.compare(modulus, [3]) > 0 else { return nil }
        let privateKey = BigUInt.limbs(fromBigEndian: privateKeyBytes)
        let shared = BigUInt.modExp(base: BigUInt.limbs(fromBigEndian: serverKey),
                                    exponent: privateKey,
                                    modulus: modulus)
        let key = md5(BigUInt.bigEndianBytes(shared, paddedTo: keyLength))
        var block = credentialFill
        let userBytes = Array(user.utf8)
        block.replaceSubrange(0..<userBytes.count, with: userBytes)
        block[userBytes.count] = 0
        let passwordBytes = Array(password.utf8)
        block.replaceSubrange(64..<(64 + passwordBytes.count), with: passwordBytes)
        block[64 + passwordBytes.count] = 0
        guard let encrypted = aesECBEncrypt(key: key, input: block) else { return nil }
        let generatorLimbs: [UInt32] = [UInt32(generator)]
        let clientKey = BigUInt.bigEndianBytes(
            BigUInt.modExp(base: generatorLimbs, exponent: privateKey, modulus: modulus),
            paddedTo: keyLength)
        return encrypted + Data(clientKey)
    }

    /// The 128-byte credentials block decrypted again, for tests that play
    /// the server side of the exchange.
    nonisolated static func appleDHDecryptCredentials(key: [UInt8], encrypted: Data) -> [UInt8]? {
        guard encrypted.count == 128 else { return nil }
        return aesECBDecrypt(key: key, input: [UInt8](encrypted))
    }

    /// MD5 of the shared secret: Apple's AES-128 key derivation.
    nonisolated private static func md5(_ bytes: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 16)
        _ = CC_MD5(bytes, CC_LONG(bytes.count), &digest)
        return digest
    }

    nonisolated private static func aesECBEncrypt(key: [UInt8], input: [UInt8]) -> Data? {
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                             key, kCCKeySizeAES128, nil,
                             input, input.count,
                             &output, output.count, &moved)
        guard status == kCCSuccess, moved == input.count else { return nil }
        return Data(output)
    }

    nonisolated private static func aesECBDecrypt(key: [UInt8], input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                             key, kCCKeySizeAES128, nil,
                             input, input.count,
                             &output, output.count, &moved)
        guard status == kCCSuccess, moved == input.count else { return nil }
        return output
    }

    // MARK: - Message builders

    /// Shared-session ClientInit: the capture must not disturb the console
    /// session the guest's user (or the display window) is looking at.
    nonisolated static func clientInit() -> Data {
        Data([1])
    }

    /// Requests only raw encoding, so the decode path is always the same one.
    nonisolated static func setEncodingsRaw() -> Data {
        var message: [UInt8] = [2]
        message += u16be(1)
        message += i32be(0)
        return Data(message)
    }

    /// One full-framebuffer, non-incremental update request.
    nonisolated static func framebufferUpdateRequest(width: UInt16, height: UInt16) -> Data {
        var message: [UInt8] = [3, 0]
        message += u16be(0)
        message += u16be(0)
        message += u16be(width)
        message += u16be(height)
        return Data(message)
    }

    // MARK: - Parsing

    nonisolated struct PixelFormat: Equatable {
        var bitsPerPixel: UInt8
        var depth: UInt8
        var bigEndian: Bool
        var trueColour: Bool
        var redMax: UInt16
        var greenMax: UInt16
        var blueMax: UInt16
        var redShift: UInt8
        var greenShift: UInt8
        var blueShift: UInt8

        var bytesPerPixel: Int { Int(bitsPerPixel) / 8 }
    }

    /// One raw framebuffer rectangle at its screen position.
    nonisolated struct Rect: Equatable {
        var x: UInt16
        var y: UInt16
        var width: UInt16
        var height: UInt16
        var pixels: Data
    }

    nonisolated static func parsePixelFormat(_ data: Data) -> PixelFormat? {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        return PixelFormat(
            bitsPerPixel: bytes[0],
            depth: bytes[1],
            bigEndian: bytes[2] != 0,
            trueColour: bytes[3] != 0,
            redMax: u16(bytes[4], bytes[5]),
            greenMax: u16(bytes[6], bytes[7]),
            blueMax: u16(bytes[8], bytes[9]),
            redShift: bytes[10],
            greenShift: bytes[11],
            blueShift: bytes[12])
    }

    nonisolated static func parseServerInit(_ data: Data) -> (width: UInt16,
                                                              height: UInt16,
                                                              format: PixelFormat)? {
        guard data.count >= 24, let format = parsePixelFormat(data.subdata(in: 4..<20)) else {
            return nil
        }
        let bytes = [UInt8](data)
        return (u16(bytes[0], bytes[1]), u16(bytes[2], bytes[3]), format)
    }

    /// The u16 rectangle count inside a FramebufferUpdate message, after
    /// the 1-byte message type: pad byte, then the count.
    nonisolated static func rectCount(inHeader bytes: [UInt8]) -> Int? {
        guard bytes.count == 3 else { return nil }
        return Int(u16(bytes[1], bytes[2]))
    }

    /// The x/y/width/height/encoding header of one update rectangle.
    nonisolated static func parseRectHeader(_ bytes: [UInt8]) -> (x: UInt16,
                                                                  y: UInt16,
                                                                  width: UInt16,
                                                                  height: UInt16,
                                                                  encoding: Int32)? {
        guard bytes.count == 12 else { return nil }
        return (u16(bytes[0], bytes[1]),
                u16(bytes[2], bytes[3]),
                u16(bytes[4], bytes[5]),
                u16(bytes[6], bytes[7]),
                i32(bytes[8], bytes[9], bytes[10], bytes[11]))
    }

    // MARK: - Pixel conversion

    /// Assembles one RGBA framebuffer from raw rects: every rect decoded per
    /// the server's pixel format and copied to its screen position. Regions
    /// no rect covered stay opaque black.
    nonisolated static func rgbaFramebuffer(width: UInt16,
                                            height: UInt16,
                                            rects: [Rect],
                                            format: PixelFormat) -> Data? {
        guard format.trueColour, format.bytesPerPixel > 0 else { return nil }
        var frame = [UInt8](repeating: 0, count: Int(width) * Int(height) * 4)
        for alphaIndex in stride(from: 3, to: frame.count, by: 4) {
            frame[alphaIndex] = 255
        }
        let maxChannel = [UInt32(format.redMax), UInt32(format.greenMax), UInt32(format.blueMax)]
        guard maxChannel.allSatisfy({ $0 > 0 }) else { return nil }

        for rect in rects {
            guard Int(rect.x) + Int(rect.width) <= Int(width),
                  Int(rect.y) + Int(rect.height) <= Int(height),
                  rect.pixels.count >= Int(rect.width) * Int(rect.height) * format.bytesPerPixel
            else { return nil }
            let pixels = [UInt8](rect.pixels)
            let bytesPerPixel = format.bytesPerPixel
            for row in 0..<Int(rect.height) {
                for column in 0..<Int(rect.width) {
                    let pixelOffset = (row * Int(rect.width) + column) * bytesPerPixel
                    var value: UInt32 = 0
                    for byteIndex in 0..<bytesPerPixel {
                        let byte = UInt32(pixels[pixelOffset + byteIndex])
                        value = format.bigEndian ? (value << 8) | byte
                                                 : value | (byte << (8 * UInt32(byteIndex)))
                    }
                    let destination = ((Int(rect.y) + row) * Int(width)
                                       + Int(rect.x) + column) * 4
                    frame[destination] = channel(value, UInt32(format.redShift), maxChannel[0])
                    frame[destination + 1] = channel(value, UInt32(format.greenShift), maxChannel[1])
                    frame[destination + 2] = channel(value, UInt32(format.blueShift), maxChannel[2])
                    frame[destination + 3] = 255
                }
            }
        }
        return Data(frame)
    }

    nonisolated private static func channel(_ value: UInt32, _ shift: UInt32, _ max: UInt32) -> UInt8 {
        let raw = (value >> shift) & max
        return UInt8(raw * 255 / max)
    }

    // MARK: - Byte helpers

    nonisolated static func u16be(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(value & 0xFF)]
    }

    nonisolated static func i32be(_ value: Int32) -> [UInt8] {
        [UInt8(UInt32(value) >> 24 & 0xFF), UInt8(UInt32(value) >> 16 & 0xFF),
         UInt8(UInt32(value) >> 8 & 0xFF), UInt8(UInt32(value) & 0xFF)]
    }

    nonisolated private static func u16(_ high: UInt8, _ low: UInt8) -> UInt16 {
        UInt16(high) << 8 | UInt16(low)
    }

    nonisolated private static func i32(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Int32 {
        Int32(UInt32(a) << 24 | UInt32(b) << 16 | UInt32(c) << 8 | UInt32(d))
    }
}
