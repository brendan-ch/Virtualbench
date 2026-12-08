import CommonCrypto
import XCTest
@testable import VirtualizationMCP

final class RFBAppleDHTests: XCTestCase {
    /// A 1024-bit odd modulus for exchange tests: 2^1024 - 155, a known
    /// prime, used here only as a well-formed odd modulus.
    private let primeBytes: [UInt8] = {
        var bytes = [UInt8](repeating: 0xFF, count: 128)
        bytes[124] = 0xFF
        bytes[125] = 0xFF
        bytes[126] = 0xFF
        bytes[127] = 0x65
        return bytes
    }()

    private func md5(_ bytes: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 16)
        _ = CC_MD5(bytes, CC_LONG(bytes.count), &digest)
        return digest
    }

    private func aesDecrypt(key: [UInt8], input: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                             key, kCCKeySizeAES128, nil,
                             input, input.count,
                             &output, output.count, &moved)
        guard status == kCCSuccess, moved == input.count else { return nil }
        return output
    }

    func testParseAppleDHParametersSplitsHeaderAndBody() {
        let header = Data([0x00, 0x05, 0x00, 0x04])
        let body = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let parameters = RFBProtocol.parseAppleDHParameters(header: header, body: body)
        XCTAssertEqual(parameters?.generator, 5)
        XCTAssertEqual(parameters?.keyLength, 4)
        XCTAssertEqual(parameters?.prime, [0x01, 0x02, 0x03, 0x04])
        XCTAssertEqual(parameters?.serverKey, [0x05, 0x06, 0x07, 0x08])
    }

    func testParseAppleDHParametersRejectsBadKeyLength() {
        XCTAssertNil(RFBProtocol.parseAppleDHParameters(header: Data([0, 5, 0, 0]),
                                                        body: Data([1, 2, 3, 4])))
        XCTAssertNil(RFBProtocol.parseAppleDHParameters(header: Data([0, 5, 0x04, 0x01]),
                                                        body: Data([1, 2, 3, 4])))
        XCTAssertNil(RFBProtocol.parseAppleDHParameters(header: Data([0, 5, 0, 4]),
                                                        body: Data([1, 2, 3])))
    }

    /// Plays the server side: derives the same shared secret from the
    /// client's public key, decrypts the credentials block, and checks the
    /// account, the password, and the random fill survive intact.
    func testAppleDHAnswerRoundTripsThroughTheServerSide() throws {
        let generator = 5
        let keyLength = primeBytes.count
        let serverPrivateBytes = [UInt8](1...40)
        let clientPrivateBytes = [UInt8](41...72)
        let fill = [UInt8](repeating: 0xA5, count: 128)

        let prime = BigUInt.limbs(fromBigEndian: primeBytes)
        let generatorLimbs: [UInt32] = [UInt32(generator)]
        let serverKey = BigUInt.bigEndianBytes(
            BigUInt.modExp(base: generatorLimbs,
                           exponent: BigUInt.limbs(fromBigEndian: serverPrivateBytes),
                           modulus: prime),
            paddedTo: keyLength)

        let answer = try XCTUnwrap(RFBProtocol.appleDHAnswer(
            generator: generator,
            keyLength: keyLength,
            prime: primeBytes,
            serverKey: serverKey,
            user: "agent",
            password: "SecRet12345678",
            privateKeyBytes: clientPrivateBytes,
            credentialFill: fill))

        XCTAssertEqual(answer.count, 128 + keyLength)

        let clientKeyBytes = [UInt8](answer.suffix(keyLength))
        let expectedClientKey = BigUInt.bigEndianBytes(
            BigUInt.modExp(base: generatorLimbs,
                           exponent: BigUInt.limbs(fromBigEndian: clientPrivateBytes),
                           modulus: prime),
            paddedTo: keyLength)
        XCTAssertEqual(clientKeyBytes, expectedClientKey)

        let shared = BigUInt.modExp(
            base: BigUInt.limbs(fromBigEndian: clientKeyBytes),
            exponent: BigUInt.limbs(fromBigEndian: serverPrivateBytes),
            modulus: prime)
        let key = md5(BigUInt.bigEndianBytes(shared, paddedTo: keyLength))

        let encrypted = [UInt8](answer.prefix(128))
        let decrypted = try XCTUnwrap(aesDecrypt(key: key, input: encrypted))
        XCTAssertEqual(Array(decrypted[0..<5]), Array("agent".utf8))
        XCTAssertEqual(decrypted[5], 0)
        XCTAssertEqual(Array(decrypted[6..<64]), Array(fill[6..<64]))
        XCTAssertEqual(Array(decrypted[64..<78]), Array("SecRet12345678".utf8))
        XCTAssertEqual(decrypted[78], 0)
        XCTAssertEqual(Array(decrypted[79..<128]), Array(fill[79..<128]))
    }

    func testAppleDHAnswerRejectsOverlongCredentials() {
        let serverKey = [UInt8](repeating: 0x11, count: primeBytes.count)
        let baseArguments: (String, String) = ("agent", "password")
        XCTAssertNotNil(RFBProtocol.appleDHAnswer(generator: 5,
                                                 keyLength: primeBytes.count,
                                                 prime: primeBytes,
                                                 serverKey: serverKey,
                                                 user: baseArguments.0,
                                                 password: baseArguments.1,
                                                 privateKeyBytes: [1, 2, 3],
                                                 credentialFill: [UInt8](repeating: 0, count: 128)))
        XCTAssertNil(RFBProtocol.appleDHAnswer(generator: 5,
                                               keyLength: primeBytes.count,
                                               prime: primeBytes,
                                               serverKey: serverKey,
                                               user: String(repeating: "u", count: 64),
                                               password: baseArguments.1,
                                               privateKeyBytes: [1, 2, 3],
                                               credentialFill: [UInt8](repeating: 0, count: 128)))
        XCTAssertNil(RFBProtocol.appleDHAnswer(generator: 5,
                                               keyLength: primeBytes.count,
                                               prime: primeBytes,
                                               serverKey: serverKey,
                                               user: baseArguments.0,
                                               password: String(repeating: "p", count: 64),
                                               privateKeyBytes: [1, 2, 3],
                                               credentialFill: [UInt8](repeating: 0, count: 128)))
    }
}
