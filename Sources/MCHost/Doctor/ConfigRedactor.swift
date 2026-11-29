import Foundation
import MCProtocol

/// The redaction every byte the doctor reads passes (spec §15.2). Two independent filters:
///
/// 1. A structured file is shown as an outline. A value is shown only when its key path is
///    on the target's allowlist (`ConfigTarget.shownKeyPaths`); every other value is a
///    placeholder that says its kind and size.
/// 2. On top of that, anything shaped like a secret is redacted wherever it is: a value
///    assigned to a name that looks secret, an `Authorization` header, a `Bearer` token, a
///    flag such as `--token`, a URL's user and password, tokens by their prefix, JWTs, and
///    32 or more characters of base64 or hex.
///
/// The second filter guesses by shape. It can hide harmless text (a UUID, a long file name
/// with digits) and it cannot know a short secret under an ordinary name, which is why the
/// allowlist comes first and no allowlist holds an environment, a header or an argument.
enum ConfigRedactor {
    static let redacted = "‹redacted›"
    /// A longer line is cut before it is scanned.
    static let maxLineBytes = 4 << 10
    static let maxOutlineLines = 2000
    /// Containers nested deeper than this are not opened.
    static let maxDepth = 32
    static let maxShownBytes = 600
    static let maxKeyBytes = 120
    static let maxNameLength = 128
    /// A run of token characters this long may be a secret.
    static let minTokenLength = 32

    /// Parts of a name that mark its value as a secret (matched in lower case).
    static let secretWords = [
        "secret", "passw", "passphrase", "pwd", "token", "credential", "auth", "bearer", "cookie", "signature",
        "apikey", "api_key", "api-key", "private_key", "private-key", "access_key", "access-key",
    ]
    /// Flags whose next word is a credential although their name does not say so.
    static let credentialFlags: Set<String> = ["-u", "--user"]

    // MARK: - Names and values

    /// Whether a key, variable or flag name says that its value is a secret: it holds one of
    /// `secretWords` or ends in "key".
    static func isSecretName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.hasSuffix("key") || secretWords.contains(where: lowered.contains)
    }

    /// Whether a value must not be shown as it is even on an allowlisted path.
    static func isSecretLooking(key: String, value: String) -> Bool {
        isSecretName(key) || redact(value) != value
    }

    /// Text of several lines, each through `redactLine`. Lines are joined with "\n".
    static func redact(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { redactLine(String($0)) }.joined(separator: "\n")
    }

    /// One line of a script, a command or a file with everything shaped like a secret
    /// replaced by `‹redacted›`. At most `maxLineBytes` of the line are kept.
    static func redactLine(_ line: String) -> String {
        let cut = SupervisorText.bounded(line, maxBytes: maxLineBytes)
        if cut.contains("-----BEGIN") { return redacted }
        return SupervisorText.bounded(hideTokens(redactFlags(redactAssignments(cut))), maxBytes: maxLineBytes)
    }

    /// One line of a JSON config file with its keys kept and no value: every string that is
    /// not a key (not followed by a colon) becomes `"‹redacted›"`, a string the line does not
    /// close is cut at its opening quote, and what is left goes through `redactLine`.
    static func keysOnly(_ line: String) -> String {
        let characters = Array(SupervisorText.bounded(line, maxBytes: maxLineBytes))
        var output = ""
        var index = 0
        while index < characters.count {
            guard characters[index] == "\"" else {
                output.append(characters[index])
                index += 1
                continue
            }
            let end = stringEnd(from: index, in: characters, quote: "\"")
            let isClosed = end <= characters.count
            var after = end
            while after < characters.count, characters[after] == " " || characters[after] == "\t" { after += 1 }
            if isClosed, after < characters.count, characters[after] == ":" {
                output += String(characters[index..<end])
            } else {
                output += "\"" + redacted + (isClosed ? "\"" : "")
            }
            index = isClosed ? end : characters.count
        }
        return redactLine(output)
    }

    // MARK: - Assignments

    /// `NAME=value`, `name: value` and `"name": "value"` where the name looks secret.
    private static func redactAssignments(_ line: String) -> String {
        let characters = Array(line)
        var output = ""
        var copied = 0
        var index = 0
        while index < characters.count {
            let separator = characters[index]
            guard separator == "=" || separator == ":", isSecretName(name(before: index, in: characters)) else {
                index += 1
                continue
            }
            var start = index + 1
            while start < characters.count, "=> \t".contains(characters[start]) { start += 1 }
            let end = valueEnd(from: start, in: characters, toLineEnd: separator == ":")
            index = end
            let value = String(characters[start..<end]).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !value.isEmpty, value != redacted else { continue }
            output += String(characters[copied..<start]) + redacted
            copied = end
        }
        return output + String(characters[copied...])
    }

    /// The name that ends just before `index`: letters, digits, `_`, `.` and `-`, with
    /// spaces and one closing quote between it and the separator skipped.
    private static func name(before index: Int, in characters: [Character]) -> String {
        var end = index
        while end > 0, characters[end - 1] == " " || characters[end - 1] == "\t" { end -= 1 }
        if end > 0, characters[end - 1] == "\"" || characters[end - 1] == "'" { end -= 1 }
        var start = end
        while start > 0, end - start < maxNameLength, isNameCharacter(characters[start - 1]) { start -= 1 }
        return String(characters[start..<end])
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "_.-".contains(character))
    }

    /// Where the value that starts at `start` ends. A quoted value ends after its closing
    /// quote, or at the line's end when it has none. A bare value after a colon runs to the
    /// next quote or the line's end; after `=` it runs to the first space or `; & | ,`
    /// outside parentheses, or to a closing parenthesis it did not open.
    private static func valueEnd(from start: Int, in characters: [Character], toLineEnd: Bool) -> Int {
        guard start < characters.count else { return start }
        let first = characters[start]
        if first == "\"" || first == "'" { return min(stringEnd(from: start, in: characters, quote: first), characters.count) }
        var index = start
        var depth = 0
        while index < characters.count {
            let character = characters[index]
            if toLineEnd {
                if character == "\"" || character == "'" { break }
            } else if character == "(" {
                depth += 1
            } else if character == ")" {
                if depth == 0 { break }
                depth -= 1
            } else if depth == 0, " \t;&|,".contains(character) {
                break
            }
            index += 1
        }
        return index
    }

    /// The index after the string that opens at `start`: after its closing quote, or past
    /// the line's end when it has none. A backslash escapes in a double-quoted string only.
    private static func stringEnd(from start: Int, in characters: [Character], quote: Character) -> Int {
        var index = start + 1
        while index < characters.count {
            if characters[index] == "\\", quote == "\"" {
                index += 2
            } else if characters[index] == quote {
                return index + 1
            } else {
                index += 1
            }
        }
        return characters.count + 1
    }

    // MARK: - Flags and shapes

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants of this file: one that does not compile fails every test.
        try! NSRegularExpression(pattern: pattern)
    }

    /// `--token value`: a flag, then its value (quoted or one word that is not a flag).
    private static let flag = expression(#"(?<![\w-])(--?[A-Za-z][A-Za-z0-9_-]{0,63})([ \t]+)("[^"]*"|'[^']*'|[^\s"'-]\S*)"#)

    private static func redactFlags(_ line: String) -> String {
        let text = line as NSString
        var output = ""
        var copied = 0
        for match in flag.matches(in: line, range: NSRange(location: 0, length: text.length)) {
            let name = text.substring(with: match.range(at: 1))
            guard isSecretName(name) || credentialFlags.contains(name) else { continue }
            let value = match.range(at: 3)
            output += text.substring(with: NSRange(location: copied, length: value.location - copied)) + redacted
            copied = value.location + value.length
        }
        return output + text.substring(from: copied)
    }

    /// Secrets known by their shape, each with what replaces it.
    private static let shapes: [(expression: NSRegularExpression, template: String)] = [
        (expression(#"(?i)\b(bearer[ \t]+)[^\s"']+"#), "$1" + redacted),
        (expression(#"([A-Za-z][A-Za-z0-9+.-]{0,31}://)[^\s/@:]{1,256}:[^\s/@]{0,256}@"#), "$1" + redacted + "@"),
        (expression(
            #"\b(?:sk-|rk-)[A-Za-z0-9_-]{8,}|\bgh[pousr]_[A-Za-z0-9]{8,}|\bgithub_pat_[A-Za-z0-9_]{8,}|\bxox[a-z]-[A-Za-z0-9-]{8,}"#
                + #"|\bAKIA[0-9A-Z]{16}\b|\bAIza[0-9A-Za-z_-]{20,}|\bglpat-[A-Za-z0-9_-]{8,}|\bsk_(?:live|test)_[A-Za-z0-9]{8,}"#
                + #"|\bnpm_[A-Za-z0-9]{20,}|\bhf_[A-Za-z0-9]{20,}"#), redacted),
        (expression(#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*"#), redacted),
    ]

    /// Text with tokens redacted by shape alone (no names): for keys and names that are shown.
    static func hideTokens(_ text: String) -> String {
        var output = text
        for shape in shapes {
            output = shape.expression.stringByReplacingMatches(
                in: output, range: NSRange(location: 0, length: (output as NSString).length), withTemplate: shape.template)
        }
        return redactRuns(output)
    }

    /// Long runs of the base64 alphabet (`A-Z a-z 0-9 + / _ -`, with up to two `=` after).
    private static func redactRuns(_ line: String) -> String {
        let characters = Array(line)
        var output = ""
        var index = 0
        while index < characters.count {
            var end = index
            while end < characters.count, isTokenCharacter(characters[end]) { end += 1 }
            guard end > index else {
                output.append(characters[index])
                index += 1
                continue
            }
            if looksRandom(characters[index..<end]) {
                while end < characters.count, characters[end] == "=" { end += 1 }
                output += redacted
            } else {
                output += String(characters[index..<end])
            }
            index = end
        }
        return output
    }

    private static func isTokenCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "+/_-".contains(character))
    }

    /// Whether a run of token characters reads as a secret, not as a word or a path: a part
    /// between slashes of `minTokenLength` or more with a digit in it; or, for a run with
    /// slashes that long, two digits, two capitals and two small letters with at most one
    /// slash in sixteen characters (base64 has few; a path has many).
    private static func looksRandom(_ run: ArraySlice<Character>) -> Bool {
        guard run.count >= minTokenLength else { return false }
        let parts = run.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains(where: { $0.count >= minTokenLength && $0.contains(where: \.isNumber) }) { return true }
        guard parts.count > 1 else { return false }
        return run.filter(\.isNumber).count >= 2 && run.filter(\.isUppercase).count >= 2 && run.filter(\.isLowercase).count >= 2
            && parts.count - 1 <= run.count / 16
    }

    // MARK: - Outline

    /// One step of a key path: an object's key or a list's index.
    private enum Part {
        case key(String)
        case index(Int)
    }

    /// A JSON value as lines of `key.path: value`, one per scalar, with an object's scalars
    /// before its containers, each in name order. A value is shown when its key path
    /// matches one of `shown` (dot-separated; `*` is any one key or index), its own key does
    /// not look secret, and what is shown still passes `redact`. At most `maxOutlineLines`.
    static func outline(json: JSONValue, shown: [String]) -> String {
        let patterns = shown.map { $0.split(separator: ".").map(String.init) }
        var lines: [String] = []
        walk(json, path: [], patterns: patterns, into: &lines)
        if lines.count > maxOutlineLines { lines = lines.prefix(maxOutlineLines) + ["… more not shown"] }
        return lines.joined(separator: "\n")
    }

    /// What stands for a value that is not shown: its kind and size, nothing of its content.
    static func placeholder(for value: JSONValue) -> String {
        switch value {
        case .string(let text): "‹redacted: string, \(text.count) chars›"
        case .number: "‹redacted: number›"
        case .bool: "‹redacted: boolean›"
        case .null: "‹redacted: null›"
        case .array(let items): "‹redacted: list, \(items.count) items›"
        case .object(let members): "‹redacted: object, \(members.count) keys›"
        }
    }

    private static func walk(_ value: JSONValue, path: [Part], patterns: [[String]], into lines: inout [String]) {
        guard lines.count <= maxOutlineLines else { return }
        switch value {
        case .object(let members) where path.count < maxDepth && !members.isEmpty:
            let sorted = members.sorted { $0.key < $1.key }
            for (key, member) in sorted where !isContainer(member) {
                walk(member, path: path + [.key(key)], patterns: patterns, into: &lines)
            }
            for (key, member) in sorted where isContainer(member) {
                walk(member, path: path + [.key(key)], patterns: patterns, into: &lines)
            }
        case .array(let items) where path.count < maxDepth && !items.isEmpty:
            for (index, item) in items.enumerated() {
                walk(item, path: path + [.index(index)], patterns: patterns, into: &lines)
            }
        default:
            let isShown = patterns.contains { matches($0, path) } && !isSecretName(SupervisorText.line(lastKey(of: path), maxBytes: .max))
            lines.append((path.isEmpty ? "(value)" : label(path)) + ": " + (isShown ? text(of: value) : hidden(value)))
        }
    }

    private static func isContainer(_ value: JSONValue) -> Bool {
        switch value {
        case .object, .array: true
        default: false
        }
    }

    /// A value that is not shown; an empty container has nothing to hide.
    private static func hidden(_ value: JSONValue) -> String {
        switch value {
        case .object(let members) where members.isEmpty: "{}"
        case .array(let items) where items.isEmpty: "[]"
        default: placeholder(for: value)
        }
    }

    /// A value on an allowlisted path. A container gets here only empty or too deep to open.
    private static func text(of value: JSONValue) -> String {
        switch value {
        case .string(let text): "\"" + shownText(text) + "\""
        case .number(let number): Self.number(number)
        case .bool(let flag): flag ? "true" : "false"
        case .null: "null"
        case .object, .array: hidden(value)
        }
    }

    /// A whole number without a fraction, anything else as Swift prints it.
    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    private static func matches(_ pattern: [String], _ path: [Part]) -> Bool {
        guard pattern.count == path.count else { return false }
        return zip(pattern, path).allSatisfy { segment, part in
            if segment == "*" { return true }
            if case .key(let key) = part { return key == segment }
            return false
        }
    }

    /// The nearest object key of a path: a list's items take the list's name.
    private static func lastKey(of path: [Part]) -> String {
        for part in path.reversed() {
            if case .key(let key) = part { return key }
        }
        return ""
    }

    /// `hooks.Stop[0].command`. Keys are shown, so each is one clean line of at most
    /// `maxKeyBytes` with nothing token-shaped in it.
    private static func label(_ path: [Part]) -> String {
        var label = ""
        for part in path {
            switch part {
            case .key(let key): label += (label.isEmpty ? "" : ".") + shownName(key)
            case .index(let index): label += "[\(index)]"
            }
        }
        return label
    }

    /// A value that may be shown, as one line of at most `maxShownBytes`. It is cleaned of
    /// hidden characters before it is redacted, so none of them can split a token in two
    /// for the scan and vanish afterwards.
    static func shownText(_ text: String) -> String {
        SupervisorText.line(redact(SupervisorText.clean(text, maxBytes: maxLineBytes)), maxBytes: maxShownBytes)
    }

    /// A key or name as it is shown: one clean line, cut, with no token in it.
    static func shownName(_ name: String, maxBytes: Int = maxKeyBytes) -> String {
        hideTokens(SupervisorText.line(name, maxBytes: maxBytes))
    }
}
