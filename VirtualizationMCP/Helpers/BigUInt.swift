import Foundation

/// Fixed-width-free big-integer arithmetic over little-endian UInt32 limbs:
/// the modular exponentiation Apple's Screen Sharing Diffie-Hellman exchange
/// (RFB security type 30) needs. Pure functions, no allocations beyond the
/// limb arrays themselves.
nonisolated enum BigUInt {
    // MARK: - Limb conversion

    /// Big-endian bytes to little-endian limbs, normalized (no zero high limbs).
    static func limbs(fromBigEndian bytes: [UInt8]) -> [UInt32] {
        var limbs: [UInt32] = []
        var index = bytes.count
        while index > 0 {
            let start = max(index - 4, 0)
            var value: UInt32 = 0
            for byteIndex in start..<index {
                value = (value << 8) | UInt32(bytes[byteIndex])
            }
            limbs.append(value)
            index = start
        }
        return normalize(limbs)
    }

    /// Little-endian limbs to exactly `count` big-endian bytes, left-padded
    /// with zeros (the wire format DH messages use).
    static func bigEndianBytes(_ limbs: [UInt32], paddedTo count: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        for limb in limbs.reversed() {
            bytes.append(UInt8((limb >> 24) & 0xFF))
            bytes.append(UInt8((limb >> 16) & 0xFF))
            bytes.append(UInt8((limb >> 8) & 0xFF))
            bytes.append(UInt8(limb & 0xFF))
        }
        while bytes.first == 0 && bytes.count > 1 { bytes.removeFirst() }
        if bytes.count > count { bytes = Array(bytes.suffix(count)) }
        while bytes.count < count { bytes.insert(0, at: 0) }
        return bytes
    }

    static func normalize(_ limbs: [UInt32]) -> [UInt32] {
        var result = limbs
        while result.last == 0 && result.count > 1 { result.removeLast() }
        return result
    }

    // MARK: - Comparison and arithmetic

    /// -1, 0, or 1 as `a` is less than, equal to, or greater than `b`.
    static func compare(_ a: [UInt32], _ b: [UInt32]) -> Int {
        let x = normalize(a)
        let y = normalize(b)
        if x.count != y.count { return x.count < y.count ? -1 : 1 }
        for index in stride(from: x.count - 1, through: 0, by: -1) where x[index] != y[index] {
            return x[index] < y[index] ? -1 : 1
        }
        return 0
    }

    /// `a - b` for `a >= b`.
    static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        let y = b + [UInt32](repeating: 0, count: max(0, a.count - b.count))
        var result = a
        var borrow: Int64 = 0
        for index in 0..<result.count {
            let difference = Int64(result[index]) - Int64(y[index]) - borrow
            if difference < 0 {
                result[index] = UInt32(difference + 0x1_0000_0000)
                borrow = 1
            } else {
                result[index] = UInt32(difference)
                borrow = 0
            }
        }
        return normalize(result)
    }

    /// `(a + b) mod modulus`, for non-negative inputs below the modulus.
    static func modAdd(_ a: [UInt32], _ b: [UInt32], _ modulus: [UInt32]) -> [UInt32] {
        let count = max(a.count, b.count) + 1
        var sum = [UInt32](repeating: 0, count: count)
        for index in 0..<a.count { sum[index] = a[index] }
        for index in 0..<b.count {
            let total = UInt64(sum[index]) + UInt64(b[index])
            sum[index] = UInt32(truncatingIfNeeded: total)
            var carry = UInt32(total >> 32)
            var next = index + 1
            while carry != 0 {
                let propagated = UInt64(sum[next]) + UInt64(carry)
                sum[next] = UInt32(truncatingIfNeeded: propagated)
                carry = UInt32(propagated >> 32)
                next += 1
            }
        }
        let normalized = normalize(sum)
        if compare(normalized, modulus) >= 0 { return subtract(normalized, modulus) }
        return normalized
    }

    /// Full schoolbook multiplication.
    static func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: a.count + b.count)
        for i in 0..<a.count {
            var carry: UInt64 = 0
            for j in 0..<b.count {
                let sum = UInt64(result[i + j]) + UInt64(a[i]) &* UInt64(b[j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var index = i + b.count
            while carry != 0 && index < result.count {
                let sum = UInt64(result[index]) + carry
                result[index] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
                index += 1
            }
        }
        return normalize(result)
    }

    // MARK: - Montgomery multiplication

    /// `-modulus[0]^-1 mod 2^32`, the constant Montgomery reduction needs.
    static func montgomeryPrime(for modulus: [UInt32]) -> UInt32 {
        let m0 = modulus[0]
        var inverse: UInt32 = 1
        for _ in 0..<6 {
            inverse = inverse &* (2 &- m0 &* inverse)
        }
        return 0 &- inverse
    }

    /// Montgomery multiplication `x·y·R^-1 mod m` for an odd modulus and
    /// inputs below it. Pads its own inputs, so callers may pass any
    /// normalized result back in.
    static func montgomeryMultiply(_ x: [UInt32], _ y: [UInt32],
                                   _ modulus: [UInt32], _ prime: UInt32) -> [UInt32] {
        let k = modulus.count
        func padToLimbCount(_ limbs: [UInt32]) -> [UInt32] {
            let normalized = normalize(limbs)
            return normalized + [UInt32](repeating: 0, count: max(0, k - normalized.count))
        }
        let paddedX = padToLimbCount(x)
        let paddedY = padToLimbCount(y)
        var t = [UInt32](repeating: 0, count: 2 * k + 2)
        for i in 0..<k {
            var carry: UInt64 = 0
            for j in 0..<k {
                let sum = UInt64(t[i + j]) + UInt64(paddedX[j]) &* UInt64(paddedY[i]) + carry
                t[i + j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var propagated = UInt64(t[i + k]) + carry
            t[i + k] = UInt32(truncatingIfNeeded: propagated)
            var overflow = UInt32(propagated >> 32)
            var index = i + k + 1
            while overflow != 0 {
                let sum = UInt64(t[index]) + UInt64(overflow)
                t[index] = UInt32(truncatingIfNeeded: sum)
                overflow = UInt32(sum >> 32)
                index += 1
            }
            let m_i = t[i] &* prime
            carry = 0
            for j in 0..<k {
                let sum = UInt64(t[i + j]) + UInt64(modulus[j]) &* UInt64(m_i) + carry
                t[i + j] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            propagated = UInt64(t[i + k]) + carry
            t[i + k] = UInt32(truncatingIfNeeded: propagated)
            overflow = UInt32(propagated >> 32)
            index = i + k + 1
            while overflow != 0 {
                let sum = UInt64(t[index]) + UInt64(overflow)
                t[index] = UInt32(truncatingIfNeeded: sum)
                overflow = UInt32(sum >> 32)
                index += 1
            }
        }
        var result = Array(t[k...2 * k])
        if compare(result, modulus) >= 0 { result = subtract(result, modulus) }
        if compare(result, modulus) >= 0 { result = subtract(result, modulus) }
        return normalize(result)
    }

    /// `value·R mod modulus` (R = 2^32k): doubling in the plain domain, so no
    /// general division is ever needed.
    static func toMontgomery(_ value: [UInt32], _ modulus: [UInt32]) -> [UInt32] {
        var result = normalize(value)
        for _ in 0..<(32 * modulus.count) {
            result = modAdd(result, result, modulus)
        }
        return result
    }

    /// `base^exponent mod modulus` for an odd modulus, square-and-multiply
    /// with the exponent scanned least-significant bit first.
    static func modExp(base: [UInt32], exponent: [UInt32], modulus: [UInt32]) -> [UInt32] {
        let montPrime = montgomeryPrime(for: modulus)
        var baseMont = toMontgomery(base, modulus)
        var resultMont = toMontgomery([UInt32(1)], modulus)
        let one: [UInt32] = [1]
        for limbIndex in 0..<exponent.count {
            var bits = exponent[limbIndex]
            for _ in 0..<32 {
                if bits & 1 == 1 {
                    resultMont = montgomeryMultiply(resultMont, baseMont, modulus, montPrime)
                }
                bits >>= 1
                if limbIndex == exponent.count - 1 && bits == 0 { break }
                baseMont = montgomeryMultiply(baseMont, baseMont, modulus, montPrime)
            }
        }
        return montgomeryMultiply(resultMont, one, modulus, montPrime)
    }
}
