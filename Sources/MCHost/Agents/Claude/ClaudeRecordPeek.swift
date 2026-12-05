/// Finds a transcript line's top-level `"type"` without decoding the line, so heavy
/// records (`api-request*`, `prompt_snapshot`, attachments, file-history snapshots) are
/// dropped for the cost of a byte scan. Nested `"type"` keys (content blocks) are skipped.
enum ClaudeRecordPeek {
    /// The range of the top-level `type` string's raw contents (escapes left as they are),
    /// or `nil` when the line is not a JSON object with a string `type` member.
    static func typeRange(in line: Substring) -> Range<String.Index>? {
        var scanner = Scanner(bytes: line.utf8)
        return scanner.topLevelType()
    }
}

private struct Scanner {
    let bytes: Substring.UTF8View
    var index: String.Index

    init(bytes: Substring.UTF8View) {
        self.bytes = bytes
        self.index = bytes.startIndex
    }

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let typeKey = Array("type".utf8)
    private static let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
    private static let scalarTerminators: Set<UInt8> = [
        UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"), 0x20, 0x09, 0x0A, 0x0D,
    ]

    mutating func topLevelType() -> Range<String.Index>? {
        skipWhitespace()
        guard consume("{") else { return nil }
        repeat {
            skipWhitespace()
            guard let key = stringRange() else { return nil }
            skipWhitespace()
            guard consume(":") else { return nil }
            skipWhitespace()
            if bytes[key].elementsEqual(Self.typeKey), let value = stringRange() {
                return value
            }
            guard skipValue() else { return nil }
            skipWhitespace()
        } while consume(",")
        return nil
    }

    private var current: UInt8? {
        index < bytes.endIndex ? bytes[index] : nil
    }

    private mutating func advance() {
        index = bytes.index(after: index)
    }

    private mutating func skipWhitespace() {
        while let byte = current, Self.whitespace.contains(byte) {
            advance()
        }
    }

    private mutating func consume(_ ascii: Unicode.Scalar) -> Bool {
        guard current == UInt8(ascii: ascii) else { return false }
        advance()
        return true
    }

    /// A string starting at the current quote: returns its contents and moves past it.
    private mutating func stringRange() -> Range<String.Index>? {
        guard current == Self.quote else { return nil }
        advance()
        let start = index
        while let byte = current {
            if byte == Self.quote {
                let range = start..<index
                advance()
                return range
            }
            advance()
            if byte == Self.backslash {
                guard current != nil else { return nil }
                advance()
            }
        }
        return nil
    }

    private mutating func skipValue() -> Bool {
        switch current {
        case nil:
            return false
        case Self.quote:
            return stringRange() != nil
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            return skipContainer()
        default:
            let start = index
            while let byte = current, !Self.scalarTerminators.contains(byte) {
                advance()
            }
            return index > start
        }
    }

    /// An object or array, nested ones and strings included. Brackets are counted, not
    /// matched: this only has to find where the value ends, not validate it.
    private mutating func skipContainer() -> Bool {
        var depth = 0
        while let byte = current {
            switch byte {
            case Self.quote:
                guard stringRange() != nil else { return false }
                continue
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                depth -= 1
            default:
                break
            }
            advance()
            if depth == 0 { return true }
        }
        return false
    }
}
