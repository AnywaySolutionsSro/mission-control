import Foundation

/// Finds a literal text in bytes in linear time (Knuth-Morris-Pratt), whatever the text and
/// the bytes are: a pattern cannot make a search slow.
///
/// ASCII letters match in either case. Every other byte must match exactly, so a non-ASCII
/// letter matches only in the case it was written in. The pattern is put in composed form
/// (NFC), and so is a name it is looked for in (the file system hands names out decomposed).
/// File content is matched as it is stored.
struct LiteralMatcher: Sendable {
    static let newline = UInt8(ascii: "\n")

    /// The pattern's UTF-8 bytes, ASCII letters in lower case.
    let pattern: [UInt8]
    /// For each prefix of the pattern, the length of its longest proper prefix that is also
    /// its suffix: where to go on from after a mismatch, without looking at a byte twice.
    let fallback: [Int]

    init(_ text: String) {
        let pattern = text.precomposedStringWithCanonicalMapping.utf8.map(Self.fold)
        var fallback = [Int](repeating: 0, count: pattern.count)
        var length = 0
        for index in pattern.indices.dropFirst() {
            while length > 0, pattern[index] != pattern[length] {
                length = fallback[length - 1]
            }
            if pattern[index] == pattern[length] { length += 1 }
            fallback[index] = length
        }
        self.pattern = pattern
        self.fallback = fallback
    }

    static func fold(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte | 0x20 : byte
    }

    /// The lines of `bytes` that hold the pattern, at most `limit`: each line's number
    /// (1-based) and its byte range without the newline. Lines end at the newline byte, so a
    /// match never spans two. `steps` counts the byte comparisons made: at most two a byte.
    func lines(in bytes: UnsafeRawBufferPointer, atMost limit: Int, steps: inout Int) -> [(number: Int, range: Range<Int>)] {
        var found: [(number: Int, range: Range<Int>)] = []
        guard !pattern.isEmpty, limit > 0 else { return found }
        var state = 0
        var number = 1
        var lineStart = 0
        var index = 0
        while index < bytes.count {
            let byte = Self.fold(bytes[index])
            index += 1
            if byte == Self.newline {
                number += 1
                lineStart = index
                state = 0
                continue
            }
            while state > 0, pattern[state] != byte {
                state = fallback[state - 1]
                steps += 1
            }
            steps += 1
            if pattern[state] == byte { state += 1 }
            guard state == pattern.count else { continue }
            // One match is enough for a line: go on from its end.
            while index < bytes.count, bytes[index] != Self.newline {
                index += 1
            }
            found.append((number, lineStart..<index))
            state = 0
            if found.count == limit { break }
        }
        return found
    }

    /// Whether `text`, in composed form, holds the pattern.
    func isFound(in text: String) -> Bool {
        var steps = 0
        var text = text.precomposedStringWithCanonicalMapping
        return text.withUTF8 { !lines(in: UnsafeRawBufferPointer($0), atMost: 1, steps: &steps).isEmpty }
    }
}
