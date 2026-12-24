import SwiftCross
import Testing

@Suite("ConstantTime")
struct ConstantTimeTests {

    private let secret = Array("s3cr3t-token".utf8)

    @Test("Inputs with the same bytes are equal")
    func sameBytes() {
        #expect(ConstantTime.equals(secret, Array("s3cr3t-token".utf8)))
    }

    @Test("One different bit makes the inputs unequal, from the first byte to the last")
    func differentByte() {
        for index in secret.indices {
            for bit in 0..<8 {
                var other = secret
                other[index] ^= 1 << bit
                #expect(!ConstantTime.equals(secret, other), "bit \(bit) of byte \(index)")
                #expect(!ConstantTime.equals(other, secret), "bit \(bit) of byte \(index)")
            }
        }
    }

    @Test("Differences do not cancel each other out")
    func severalDifferentBytes() {
        // Adding the differences up instead of collecting their bits would overflow back to 0 here.
        #expect(!ConstantTime.equals([0x80, 0x80], [0x00, 0x00]))
        #expect(!ConstantTime.equals([0x01, 0x02], [0x02, 0x01]))
    }

    @Test("Different lengths are unequal, even if only zeros are missing")
    func differentLengths() {
        #expect(!ConstantTime.equals(secret, secret.dropLast()))
        #expect(!ConstantTime.equals(secret.dropLast(), secret))
        #expect(!ConstantTime.equals(secret, secret + [0]))
        #expect(!ConstantTime.equals(secret + [0], secret))
    }

    @Test("An empty input equals only another empty one")
    func emptyInputs() {
        let empty: [UInt8] = []
        #expect(ConstantTime.equals(empty, empty))
        #expect(!ConstantTime.equals(empty, secret))
        #expect(!ConstantTime.equals(secret, empty))
        #expect(!ConstantTime.equals(empty, [0]))
    }

    @Test("Byte collections of different types compare by their bytes")
    func mixedTypes() {
        let data = Data(secret)
        #expect(ConstantTime.equals(data, secret))
        #expect(ConstantTime.equals(secret, data))
        #expect(ConstantTime.equals("s3cr3t-token".utf8, data))
        #expect(!ConstantTime.equals(data, Array("s3cr3t-tokem".utf8)))

        // The indices of a slice do not start at 0.
        let header = Data("Bearer s3cr3t-token".utf8)
        #expect(ConstantTime.equals(header.dropFirst(7), secret))
        #expect(!ConstantTime.equals(header.dropFirst(6), secret))
    }

    @Test("Every byte of both inputs is read, whatever they hold", arguments: [
        "s3cr3t-token",
        "x3cr3t-token",
        "s3cr3t-tokex",
        "s3cr3t",
        "s3cr3t-token-and-more",
        "",
    ])
    func readsEveryByte(guess: String) {
        let secret = ObservedBytes(self.secret)
        let guess = ObservedBytes(Array(guess.utf8))
        _ = ConstantTime.equals(secret, guess)
        #expect(secret.readIndices == Array(secret.indices))
        #expect(guess.readIndices == Array(guess.indices))
    }
}

/// Bytes that note which of them have been read.
private struct ObservedBytes: Collection {
    private final class Reads {
        var indices: [Int] = []
    }

    private let bytes: [UInt8]
    private let reads = Reads()

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var readIndices: [Int] { reads.indices }

    var startIndex: Int { bytes.startIndex }
    var endIndex: Int { bytes.endIndex }

    func index(after index: Int) -> Int {
        bytes.index(after: index)
    }

    subscript(index: Int) -> UInt8 {
        reads.indices.append(index)
        return bytes[index]
    }
}
