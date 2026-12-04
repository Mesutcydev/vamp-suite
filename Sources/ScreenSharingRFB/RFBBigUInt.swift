import Foundation

/// Minimal, zero-dependency arbitrary-precision unsigned integer used for
/// Diffie-Hellman modular exponentiation in Apple Remote Desktop / macOS
/// Screen Sharing authentication (RFB Security Type 30).
///
/// Limbs are stored in little-endian base-2^64 order with no trailing zero limbs.
public struct RFBBigUInt: Equatable, Sendable {
    public private(set) var limbs: [UInt64]

    public static let zero = RFBBigUInt(limbs: [])
    public static let one = RFBBigUInt(limbs: [1])

    public init(limbs: [UInt64]) {
        var trimmed = limbs
        while trimmed.last == 0 {
            trimmed.removeLast()
        }
        self.limbs = trimmed
    }

    public init(_ value: UInt64) {
        self.limbs = value == 0 ? [] : [value]
    }

    public init(bigEndianBytes data: Data) {
        let bytes = Array(data)
        var firstNonZero = 0
        while firstNonZero < bytes.count && bytes[firstNonZero] == 0 {
            firstNonZero += 1
        }
        let significant = bytes[firstNonZero...]
        guard !significant.isEmpty else {
            self.init(limbs: [])
            return
        }
        let limbCount = (significant.count + 7) / 8
        var result = [UInt64](repeating: 0, count: limbCount)
        var byteIndex = significant.endIndex - 1
        var limbIndex = 0
        var shift: UInt64 = 0
        while true {
            result[limbIndex] |= UInt64(significant[byteIndex]) << shift
            if byteIndex == significant.startIndex { break }
            byteIndex -= 1
            shift += 8
            if shift == 64 {
                shift = 0
                limbIndex += 1
            }
        }
        self.init(limbs: result)
    }

    /// Serializes to big-endian bytes, zero-padded on the left (or truncated on
    /// the left if larger, though `mod p` values always fit in `p`'s byte length).
    public func toBigEndianBytes(paddedTo length: Int) -> Data {
        guard length > 0 else { return Data() }
        var output = [UInt8](repeating: 0, count: length)
        var outIndex = length - 1
        for limb in limbs {
            var value = limb
            for _ in 0..<8 {
                if outIndex < 0 { break }
                output[outIndex] = UInt8(value & 0xFF)
                value >>= 8
                outIndex -= 1
            }
            if outIndex < 0 { break }
        }
        return Data(output)
    }

    public var isZero: Bool { limbs.isEmpty }

    public var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - top.leadingZeroBitCount)
    }

    public func bit(at index: Int) -> Bool {
        let limbIndex = index / 64
        guard limbIndex < limbs.count else { return false }
        let bitOffset = index % 64
        return (limbs[limbIndex] & (UInt64(1) << bitOffset)) != 0
    }

    public static func compare(_ lhs: RFBBigUInt, _ rhs: RFBBigUInt) -> Int {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count ? -1 : 1
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i] ? -1 : 1
            }
        }
        return 0
    }

    public static func < (lhs: RFBBigUInt, rhs: RFBBigUInt) -> Bool {
        compare(lhs, rhs) < 0
    }

    public static func >= (lhs: RFBBigUInt, rhs: RFBBigUInt) -> Bool {
        compare(lhs, rhs) >= 0
    }

    public static func + (lhs: RFBBigUInt, rhs: RFBBigUInt) -> RFBBigUInt {
        let maxCount = max(lhs.limbs.count, rhs.limbs.count)
        var result = [UInt64](repeating: 0, count: maxCount + 1)
        var carry: UInt64 = 0
        for i in 0..<maxCount {
            let a = i < lhs.limbs.count ? lhs.limbs[i] : 0
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (s1, o1) = a.addingReportingOverflow(b)
            let (s2, o2) = s1.addingReportingOverflow(carry)
            result[i] = s2
            carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        result[maxCount] = carry
        return RFBBigUInt(limbs: result)
    }

    /// Requires `lhs >= rhs`.
    public static func - (lhs: RFBBigUInt, rhs: RFBBigUInt) -> RFBBigUInt {
        precondition(lhs >= rhs, "RFBBigUInt subtraction underflow")
        var result = lhs.limbs
        var borrow: UInt64 = 0
        for i in 0..<result.count {
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (d1, o1) = result[i].subtractingReportingOverflow(b)
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            result[i] = d2
            borrow = (o1 ? 1 : 0) + (o2 ? 1 : 0)
        }
        return RFBBigUInt(limbs: result)
    }

    public static func * (lhs: RFBBigUInt, rhs: RFBBigUInt) -> RFBBigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var result = [UInt64](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = lhs.limbs[i]
            for j in 0..<rhs.limbs.count {
                let (hi, lo) = a.multipliedFullWidth(by: rhs.limbs[j])
                let (s1, o1) = result[i + j].addingReportingOverflow(lo)
                let (s2, o2) = s1.addingReportingOverflow(carry)
                result[i + j] = s2
                carry = hi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            var k = i + rhs.limbs.count
            while carry > 0 {
                let (s, o) = result[k].addingReportingOverflow(carry)
                result[k] = s
                carry = o ? 1 : 0
                k += 1
            }
        }
        return RFBBigUInt(limbs: result)
    }

    public func shiftedLeft(by bits: Int) -> RFBBigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 64
        let bitShift = bits % 64
        var result = [UInt64](repeating: 0, count: limbs.count + wordShift + (bitShift > 0 ? 1 : 0))
        if bitShift == 0 {
            for i in 0..<limbs.count {
                result[i + wordShift] = limbs[i]
            }
        } else {
            var carry: UInt64 = 0
            let invShift = 64 - bitShift
            for i in 0..<limbs.count {
                result[i + wordShift] = (limbs[i] << bitShift) | carry
                carry = limbs[i] >> invShift
            }
            result[limbs.count + wordShift] = carry
        }
        return RFBBigUInt(limbs: result)
    }

    public func shiftedRight(by bits: Int) -> RFBBigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 64
        guard wordShift < limbs.count else { return .zero }
        let bitShift = bits % 64
        let newCount = limbs.count - wordShift
        var result = [UInt64](repeating: 0, count: newCount)
        if bitShift == 0 {
            for i in 0..<newCount {
                result[i] = limbs[i + wordShift]
            }
        } else {
            let invShift = 64 - bitShift
            for i in 0..<newCount {
                var value = limbs[i + wordShift] >> bitShift
                if i + wordShift + 1 < limbs.count {
                    value |= limbs[i + wordShift + 1] << invShift
                }
                result[i] = value
            }
        }
        return RFBBigUInt(limbs: result)
    }

    /// Computes `self % modulus` using Knuth-style normalized limb division (fast for 1024/2048-bit DH).
    public func modulo(_ modulus: RFBBigUInt) -> RFBBigUInt {
        precondition(!modulus.isZero, "Division by zero")
        if self < modulus { return self }
        if modulus.limbs.count == 1 {
            let divisor = modulus.limbs[0]
            var remainder: UInt64 = 0
            for limb in limbs.reversed() {
                (_, remainder) = divisor.dividingFullWidth((high: remainder, low: limb))
            }
            return RFBBigUInt(remainder)
        }

        // Normalize so the top bit of the divisor's MSB limb is 1.
        let shift = modulus.limbs.last!.leadingZeroBitCount
        var u = self.shiftedLeft(by: shift).limbs
        let v = modulus.shiftedLeft(by: shift).limbs
        let n = v.count
        let m = u.count - n
        u.append(0) // extra top limb for u[j + n]

        let vn1 = v[n - 1]
        let vn2 = v[n - 2]

        for j in stride(from: m, through: 0, by: -1) {
            let ujn = u[j + n]
            let ujn1 = u[j + n - 1]
            let ujn2 = u[j + n - 2]

            var qhat: UInt64
            var rhat: UInt64
            if ujn >= vn1 {
                qhat = UInt64.max
                // Check overflow in rhat = ujn1 + vn1
                let (sum, ovf) = ujn1.addingReportingOverflow(vn1)
                rhat = sum
                if !ovf {
                    while true {
                        let (pHi, pLo) = qhat.multipliedFullWidth(by: vn2)
                        if pHi > rhat || (pHi == rhat && pLo > ujn2) {
                            qhat -= 1
                            let (nextR, nextOvf) = rhat.addingReportingOverflow(vn1)
                            rhat = nextR
                            if nextOvf { break }
                        } else {
                            break
                        }
                    }
                }
            } else {
                (qhat, rhat) = vn1.dividingFullWidth((high: ujn, low: ujn1))
                while true {
                    let (pHi, pLo) = qhat.multipliedFullWidth(by: vn2)
                    if pHi > rhat || (pHi == rhat && pLo > ujn2) {
                        qhat -= 1
                        let (nextR, nextOvf) = rhat.addingReportingOverflow(vn1)
                        rhat = nextR
                        if nextOvf { break }
                    } else {
                        break
                    }
                }
            }

            if qhat == 0 { continue }

            // Multiply and subtract: u[j...(j+n)] -= qhat * v[0..<n]
            var borrow: UInt64 = 0
            for i in 0..<n {
                let (pHi, pLo) = qhat.multipliedFullWidth(by: v[i])
                let (s1, o1) = u[j + i].subtractingReportingOverflow(pLo)
                let (s2, o2) = s1.subtractingReportingOverflow(borrow)
                u[j + i] = s2
                borrow = pHi &+ (o1 ? 1 : 0) &+ (o2 ? 1 : 0)
            }
            let (topDiff, underflow) = u[j + n].subtractingReportingOverflow(borrow)
            u[j + n] = topDiff

            if underflow {
                // Add back v once
                var carry: UInt64 = 0
                for i in 0..<n {
                    let (s1, o1) = u[j + i].addingReportingOverflow(v[i])
                    let (s2, o2) = s1.addingReportingOverflow(carry)
                    u[j + i] = s2
                    carry = (o1 ? 1 : 0) + (o2 ? 1 : 0)
                }
                u[j + n] = u[j + n] &+ carry
            }
        }

        let remainder = RFBBigUInt(limbs: Array(u[0..<n]))
        return remainder.shiftedRight(by: shift)
    }

    /// Computes `(self ^ exponent) mod modulus` via binary square-and-multiply.
    public func modPow(exponent: RFBBigUInt, modulus: RFBBigUInt) -> RFBBigUInt {
        precondition(!modulus.isZero, "Modulus must be non-zero")
        if modulus == .one { return .zero }
        var result = RFBBigUInt.one
        var base = self.modulo(modulus)
        let bits = exponent.bitWidth
        for i in 0..<bits {
            if exponent.bit(at: i) {
                result = (result * base).modulo(modulus)
            }
            if i + 1 < bits {
                base = (base * base).modulo(modulus)
            }
        }
        return result
    }
}
