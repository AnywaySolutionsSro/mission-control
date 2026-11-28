import Foundation

/// Validation for the few fields Mission Control reads from Claude Code's hook and status
/// line input. Both `mc-hook` (before relaying) and the host (on receipt) apply the same
/// rules, so a field is either valid or absent: never trusted as it came.
public enum HookFields {
    public static let maxToolNameBytes = 128
    public static let maxTokenBytes = 32
    public static let maxPathBytes = 1_024
    public static let maxModelLength = 64
    /// A percentage above this is nonsense, not a nearly full window: it is dropped.
    static let maxPlausiblePercent = 200.0
    static let maxCostUSD = 1_000_000.0
    /// Epoch seconds before 2001 or after about 5138 are not reset times.
    static let epochRange = 1_000_000_000.0...100_000_000_000.0
    static let maxDateStringBytes = 64

    /// A tool name such as `Bash` or `mcp__github__create_issue`: ASCII letters, digits, `_ . : -`.
    public static func toolName(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue,
              (1...maxToolNameBytes).contains(text.utf8.count),
              text.utf8.allSatisfy({ isAlphanumeric($0) || "_.:-".utf8.contains($0) })
        else { return nil }
        return text
    }

    /// A lowercase enum word from Claude (`startup`, `prompt_input_exit`): `a-z` and `_`.
    public static func token(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue,
              (1...maxTokenBytes).contains(text.utf8.count),
              text.utf8.allSatisfy({ (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || $0 == UInt8(ascii: "_") })
        else { return nil }
        return text
    }

    /// A string of at most `maxPathBytes` with no control characters, not yet checked as a path.
    public static func boundedPath(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue,
              (1...maxPathBytes).contains(text.utf8.count),
              !text.unicodeScalars.contains(where: isControl)
        else { return nil }
        return text
    }

    /// The absolute path of a main session transcript: exactly
    /// `<home>/.claude/projects/<project>/<name>.jsonl`, with no empty, `.` or `..` component.
    /// A leading `~/` means `home`.
    public static func transcriptPath(_ raw: String, home: String) -> String? {
        guard let bounded = boundedPath(.string(raw)), home.hasPrefix("/") else { return nil }
        let homePath = home.hasSuffix("/") ? String(home.dropLast()) : home
        let path = bounded.hasPrefix("~/") ? homePath + bounded.dropFirst() : bounded
        let root = homePath + "/.claude/projects/"
        guard path.hasPrefix(root) else { return nil }
        let rest = path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false)
        guard rest.count == 2,
              rest.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let file = rest.last, file.hasSuffix(".jsonl"), file.count > ".jsonl".count
        else { return nil }
        return path
    }

    /// A model's display name as plain single-line text, or `nil` when nothing is left.
    public static func modelName(_ value: JSONValue?) -> String? {
        guard let text = value?.stringValue else { return nil }
        let plain = TextSanitizer.plain(text, maxLength: maxModelLength)
        return plain.isEmpty ? nil : plain
    }

    /// A share used, clamped to 0...100; negative, non-finite or absurd values are dropped.
    public static func percent(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite,
              (0...maxPlausiblePercent).contains(number)
        else { return nil }
        return min(number, 100)
    }

    /// A cost estimate in US dollars (for a subscription, a list-price estimate, not a bill).
    public static func cost(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite, (0...maxCostUSD).contains(number) else { return nil }
        return number
    }

    /// A reset time as epoch seconds: Claude sends either a number of seconds or an
    /// ISO-8601 string.
    public static func epochSeconds(_ value: JSONValue?) -> Double? {
        let seconds: Double?
        switch value {
        case .number(let number)?:
            seconds = number
        case .string(let text)? where text.utf8.count <= maxDateStringBytes:
            seconds = isoDate(text)?.timeIntervalSince1970
        default:
            seconds = nil
        }
        guard let seconds, seconds.isFinite, epochRange.contains(seconds) else { return nil }
        return seconds
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    /// C0 controls (newline and tab included), DEL and the C1 controls.
    public static func hasControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isControl)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }
}
