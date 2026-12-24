//
//  ConstantTime.swift
//  SwiftCross
//
//  `==` may stop at the first byte that differs, so checking a secret (a bearer
//  token, an HMAC, a webhook challenge) with it tells an attacker how much of a
//  guess was right. Foundation has no portable comparison that avoids this.
//
//  SwiftCross provides one, so packages that check a secret don't each need to
//  write their own.
//

/// Comparisons of secrets whose running time does not depend on where the
/// inputs differ.
public enum ConstantTime {
    /// Whether `lhs` and `rhs` hold the same bytes.
    ///
    /// Every byte of the longer one is read, whatever they hold, so the running
    /// time gives away at most the lengths: neither whether the inputs match nor
    /// where they differ. Inputs of different lengths are never equal.
    ///
    /// Any two collections of bytes can be compared, such as `[UInt8]`, `Data`
    /// and `String.UTF8View`, and neither is copied. A collection that computes
    /// its bytes as they are read adds the time that takes.
    public static func equals<L: Collection<UInt8>, R: Collection<UInt8>>(_ lhs: L, _ rhs: R) -> Bool {
        let lhsCount = lhs.count
        let rhsCount = rhs.count
        // The shorter input is padded with zeros, which the longer one can hold
        // too, so different lengths count as a difference by themselves.
        var difference: UInt8 = lhsCount == rhsCount ? 0 : 1
        var lhsBytes = lhs.makeIterator()
        var rhsBytes = rhs.makeIterator()
        for _ in 0..<max(lhsCount, rhsCount) {
            difference |= (lhsBytes.next() ?? 0) ^ (rhsBytes.next() ?? 0)
        }
        return difference == 0
    }
}
