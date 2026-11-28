import Foundation

/// Tolerant readers for Claude Code transcript JSON. The format is internal to Claude Code
/// and changes between versions, so every field is optional and every type is checked.
enum ClaudeJSON {
    typealias Object = [String: Any]

    static let maxIdentifierBytes = 128
    static let maxTimestampBytes = 64
    /// Content blocks read from one record; the rest are ignored.
    static let maxBlocks = 512

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let whole = Date.ISO8601FormatStyle()

    static func object(from line: Substring) -> Object? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object
    }

    static func isTrue(_ value: Any?) -> Bool {
        value as? Bool == true
    }

    /// An ISO-8601 timestamp, with or without fractional seconds.
    static func timestamp(_ value: Any?) -> Date? {
        guard let text = value as? String, text.utf8.count <= maxTimestampBytes else { return nil }
        if let date = try? fractional.parse(text) { return date }
        return try? whole.parse(text)
    }

    /// A record uuid or `toolu_…` id: 1 to 128 bytes of `[A-Za-z0-9._:-]`, else `nil`.
    static func identifier(_ value: Any?) -> String? {
        guard let text = value as? String,
              (1...maxIdentifierBytes).contains(text.utf8.count),
              text.utf8.allSatisfy(isIdentifierByte)
        else { return nil }
        return text
    }

    /// A string id, or a whole number written as one (Task ids come in both forms).
    static func looseIdentifier(_ value: Any?) -> String? {
        if let number = value as? Int { return String(number) }
        return identifier(value)
    }

    /// A message's content as blocks: a plain string is one text block.
    static func blocks(_ content: Any?) -> [Any] {
        if let text = content as? String { return [["type": "text", "text": text] as Object] }
        guard let blocks = content as? [Any] else { return [] }
        return Array(blocks.prefix(maxBlocks))
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }
}
