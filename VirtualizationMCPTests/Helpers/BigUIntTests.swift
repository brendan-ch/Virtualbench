import XCTest
@testable import VirtualizationMCP

final class BigUIntTests: XCTestCase {
    private func limbsOf(_ bytes: [UInt8]) -> [UInt32] {
        BigUInt.limbs(fromBigEndian: bytes)
    }

    func testByteRoundTrip() {
        let value: [UInt32] = [0xDEADBEEF, 0x00000001]
        let bytes = BigUInt.bigEndianBytes(value, paddedTo: 8)
        XCTAssertEqual(bytes, [0x00, 0x00, 0x00, 0x01, 0xDE, 0xAD, 0xBE, 0xEF])
        XCTAssertEqual(BigUInt.limbs(fromBigEndian: bytes), value)
    }

    func testBigEndianBytesLeftPadsAndTrims() {
        XCTAssertEqual(BigUInt.bigEndianBytes([1], paddedTo: 4), [0, 0, 0, 1])
        XCTAssertEqual(BigUInt.bigEndianBytes([0, 1], paddedTo: 5), [1, 0, 0, 0, 0])
        XCTAssertEqual(BigUInt.bigEndianBytes([0, 0, 1], paddedTo: 9),
                       [1, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    func testFermatIdentity() {
        let prime = limbsOf([0x00, 0x01, 0x00, 0x01])
        let base: [UInt32] = [12345]
        XCTAssertEqual(BigUInt.modExp(base: base, exponent: prime, modulus: prime), base)
    }

    func testModularAddAgainstHandComputedValues() {
        XCTAssertEqual(BigUInt.modAdd([0xFFFFFFFF], [2], [0, 1]), [1])
        XCTAssertEqual(BigUInt.modAdd([5], [5], [7]), [3])
        XCTAssertEqual(BigUInt.modAdd([5], [1], [7]), [6])
    }

    func testCompareAndSubtract() {
        XCTAssertEqual(BigUInt.compare([1, 2], [3, 1]), 1)
        XCTAssertEqual(BigUInt.compare([1, 2], [1, 2]), 0)
        XCTAssertEqual(BigUInt.compare([9, 1], [0, 2]), -1)
        XCTAssertEqual(BigUInt.subtract([0, 1], [2]), [0xFFFFFFFE])
    }

    /// A reduction reference independent of the Montgomery path: Horner over
    /// the value's bits using only the hand-verified `modAdd`.
    private func naiveMod(_ value: [UInt32], _ modulus: [UInt32]) -> [UInt32] {
        let normalized = BigUInt.normalize(value)
        let topLimb = normalized[normalized.count - 1]
        var bitIndex = (normalized.count - 1) * 32 + (32 - topLimb.leadingZeroBitCount) - 1
        var result: [UInt32] = [0]
        while bitIndex >= 0 {
            result = BigUInt.modAdd(result, result, modulus)
            if (normalized[bitIndex / 32] >> UInt32(bitIndex % 32)) & 1 == 1 {
                result = BigUInt.modAdd(result, [1], modulus)
            }
            bitIndex -= 1
        }
        return result
    }

    private func naiveModExp(base: [UInt32], exponent: [UInt32], modulus: [UInt32]) -> [UInt32] {
        var result: [UInt32] = [1]
        var baseAccumulator = naiveMod(base, modulus)
        for limbIndex in 0..<exponent.count {
            for bitOffset in 0..<32 {
                if (exponent[limbIndex] >> UInt32(bitOffset)) & 1 == 1 {
                    result = naiveMod(BigUInt.multiply(result, baseAccumulator), modulus)
                }
                baseAccumulator = naiveMod(BigUInt.multiply(baseAccumulator, baseAccumulator), modulus)
            }
        }
        return result
    }

    func testMontgomeryMultiplyMatchesNaiveReduction() {
        let modulus: [UInt32] = [1, 0, 1]
        let montPrime = BigUInt.montgomeryPrime(for: modulus)
        XCTAssertEqual(modulus[0] &* montPrime, 0xFFFFFFFF)
        let cases: [([UInt32], [UInt32])] = [
            ([2], [3]),
            ([12345], [6789]),
            ([0xFFFFFFFF, 0x12345678], [0x89ABCDEF]),
        ]
        for casePair in cases {
            let montProduct = BigUInt.montgomeryMultiply(
                BigUInt.toMontgomery(casePair.0, modulus),
                BigUInt.toMontgomery(casePair.1, modulus),
                modulus, montPrime)
            let plain = BigUInt.montgomeryMultiply(
                montProduct, [1], modulus, montPrime)
            XCTAssertEqual(plain, naiveMod(BigUInt.multiply(casePair.0, casePair.1), modulus))
        }
    }

    func testModExpMatchesNaiveSquareAndMultiply() {
        let modulus: [UInt32] = [1, 0, 1]
        let cases: [([UInt32], [UInt32])] = [
            ([3], [25]),
            ([0x1000000], [0, 1]),
            ([0x89ABCDEF, 0x12345678], [7, 99]),
        ]
        for casePair in cases {
            XCTAssertEqual(BigUInt.modExp(base: casePair.0, exponent: casePair.1, modulus: modulus),
                           naiveModExp(base: casePair.0, exponent: casePair.1, modulus: modulus))
        }
    }

    /// The 4096-bit MODP group macOS's Screen Sharing sends (RFC 3526 group
    /// 14), exercised at full width: small exponents have hand-checkable
    /// powers.
    func testFullWidthRFC3526GroupExponentiation() {
        let primeBytes: [UInt8] = [
            0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
            0xC9, 0x0F, 0xDA, 0xA2, 0x21, 0x68, 0xC2, 0x34,
            0xC4, 0xC6, 0x62, 0x8B, 0x80, 0xDC, 0x1C, 0xD1,
            0x29, 0x02, 0x4E, 0x08, 0x8A, 0x67, 0xCC, 0x74,
            0x02, 0x0B, 0xBE, 0xA6, 0x3B, 0x13, 0x9B, 0x22,
            0x51, 0x4A, 0x08, 0x79, 0x8E, 0x34, 0x04, 0xDD,
            0xEF, 0x95, 0x19, 0xB3, 0xCD, 0x3A, 0x48, 0x31,
            0xD8, 0x88, 0x99, 0x06, 0x08, 0x65, 0x53, 0x11,
        ]
        let fullPrime = primeBytes + [UInt8](repeating: 0xFF, count: 512 - primeBytes.count)
        let prime = limbsOf(fullPrime)
        let squared = BigUInt.modExp(base: [5], exponent: [2], modulus: prime)
        XCTAssertEqual(BigUInt.bigEndianBytes(squared, paddedTo: 512).suffix(8),
                       [0, 0, 0, 0, 0, 0, 0, 0x19])
        let cubed = BigUInt.modExp(base: [5], exponent: [3], modulus: prime)
        XCTAssertEqual(BigUInt.bigEndianBytes(cubed, paddedTo: 512).suffix(8),
                       [0, 0, 0, 0, 0, 0, 0, 0x7D])
    }
}
