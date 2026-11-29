import Foundation

/// A TOML value as the line scanner reads it.
enum TomlValue: Equatable, Sendable {
    /// A one-line string, basic or literal.
    case string(String)
    /// A number, a boolean or a date: one word of plain characters.
    case bare(String)
    /// Anything else (a list, an inline table, a string of several lines, or text the
    /// scanner cannot read): nothing of it is kept.
    case hidden
}

/// What `TomlScanner` read from a file, in the file's order.
struct TomlScan: Equatable, Sendable {
    enum Item: Equatable, Sendable {
        case table([String], isArray: Bool)
        /// `table` is nil after a table header that could not be read: the key belongs nowhere.
        case pair(table: [String]?, key: [String], value: TomlValue)
        /// A line (1-based) that is not a table, a key, a comment or part of a value.
        case unknown(line: Int)
    }

    var items: [Item] = []
    /// Whether the file has more lines than the scanner reads.
    var cut = false

    /// The full key path of every key that belongs to a table, with its value.
    var pairs: [(path: [String], value: TomlValue)] {
        items.compactMap { item in
            guard case .pair(let table?, let key, let value) = item else { return nil }
            return (table + key, value)
        }
    }

    /// The one-line strings below `prefix`, by the rest of their key path.
    func strings(under prefix: [String]) -> [[String]: String] {
        var found: [[String]: String] = [:]
        for pair in pairs where pair.path.starts(with: prefix) {
            if case .string(let text) = pair.value { found[Array(pair.path.dropFirst(prefix.count))] = text }
        }
        return found
    }
}

/// A line scanner for `~/.codex/config.toml` (spec §15.2), deliberately not a parser: it
/// knows table headers, `key = value` lines, comments and where a value of several lines
/// ends. It never needs to understand a value to hide it, and a line it cannot read yields
/// no value at all.
enum TomlScanner {
    static let maxLines = 5000
    /// A longer line is cut before it is scanned, so a string on it never closes.
    static let maxLineBytes = 4 << 10
    static let maxBareLength = 64

    /// A value still open at the end of its line.
    private enum Open {
        /// A string of several lines, until its closing delimiter.
        case text(closer: String)
        /// A list or inline table, until its brackets balance.
        case brackets(depth: Int)
    }

    static func scan(_ text: String) -> TomlScan {
        var scan = TomlScan()
        var table: [String]? = []
        var open: Open?
        for (number, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            guard number < maxLines else {
                scan.cut = true
                break
            }
            let line = Array(SupervisorText.bounded(String(raw), maxBytes: maxLineBytes))
            switch open {
            case .text(let closer):
                if String(line).contains(closer) { open = nil }
            case .brackets(let depth):
                let now = depth + bracketDepth(line, from: 0)
                open = now > 0 ? .brackets(depth: now) : nil
            case nil:
                let start = skipSpaces(line, from: 0)
                guard start < line.count, line[start] != "#" else { continue }
                if line[start] == "[" {
                    let header = tableHeader(line, from: start)
                    table = header?.path
                    scan.items.append(header.map { .table($0.path, isArray: $0.isArray) } ?? .unknown(line: number + 1))
                } else if let key = keyPath(line, from: start), key.next < line.count, line[key.next] == "=" {
                    let value = value(line, from: skipSpaces(line, from: key.next + 1))
                    open = value.open
                    scan.items.append(.pair(table: table, key: key.path, value: value.value))
                } else {
                    scan.items.append(.unknown(line: number + 1))
                }
            }
        }
        return scan
    }

    // MARK: - Lines

    private static func skipSpaces(_ line: [Character], from start: Int) -> Int {
        var index = start
        while index < line.count, line[index] == " " || line[index] == "\t" { index += 1 }
        return index
    }

    /// Whether nothing but spaces and a comment follows.
    private static func endsLine(_ line: [Character], from start: Int) -> Bool {
        let index = skipSpaces(line, from: start)
        return index == line.count || line[index] == "#"
    }

    /// `[a.b]` or `[[a.b]]`, alone on its line.
    private static func tableHeader(_ line: [Character], from start: Int) -> (path: [String], isArray: Bool)? {
        let isArray = start + 1 < line.count && line[start + 1] == "["
        let brackets = isArray ? 2 : 1
        guard let key = keyPath(line, from: start + brackets) else { return nil }
        let closes = key.next + brackets <= line.count && line[key.next..<key.next + brackets].allSatisfy { $0 == "]" }
        return closes && endsLine(line, from: key.next + brackets) ? (key.path, isArray) : nil
    }

    /// A dotted key: bare (`A-Z a-z 0-9 _ -`) or quoted components. `next` is the index of
    /// what follows it, spaces skipped.
    private static func keyPath(_ line: [Character], from start: Int) -> (path: [String], next: Int)? {
        var path: [String] = []
        var index = start
        var hasMore = true
        while hasMore {
            index = skipSpaces(line, from: index)
            guard index < line.count else { return nil }
            if line[index] == "\"" || line[index] == "'" {
                guard let string = string(line, from: index) else { return nil }
                path.append(string.text)
                index = string.next
            } else {
                let end = line[index...].firstIndex { !isBareKeyCharacter($0) } ?? line.count
                guard end > index else { return nil }
                path.append(String(line[index..<end]))
                index = end
            }
            index = skipSpaces(line, from: index)
            hasMore = index < line.count && line[index] == "."
            if hasMore { index += 1 }
        }
        return (path, index)
    }

    static func isBareKeyCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }

    /// The one-line string that opens at `start`. In a basic string `\"` and `\\` are
    /// unescaped and every other escape is kept as written; a literal string has none.
    private static func string(_ line: [Character], from start: Int) -> (text: String, next: Int)? {
        let quote = line[start]
        var text = ""
        var index = start + 1
        while index < line.count {
            let character = line[index]
            if character == quote { return (text, index + 1) }
            if character == "\\", quote == "\"", index + 1 < line.count {
                let escaped = line[index + 1]
                text += escaped == "\"" || escaped == "\\" ? String(escaped) : "\\" + String(escaped)
                index += 2
            } else {
                text.append(character)
                index += 1
            }
        }
        return nil
    }

    /// The value that starts at `start`, and what of it is still open when the line ends.
    private static func value(_ line: [Character], from start: Int) -> (value: TomlValue, open: Open?) {
        guard start < line.count else { return (.hidden, nil) }
        let rest = String(line[start...])
        for closer in ["\"\"\"", "'''"] where rest.hasPrefix(closer) {
            return (.hidden, rest.dropFirst(3).contains(closer) ? nil : .text(closer: closer))
        }
        switch line[start] {
        case "\"", "'":
            guard let string = string(line, from: start), endsLine(line, from: string.next) else { return (.hidden, nil) }
            return (.string(string.text), nil)
        case "[", "{":
            let depth = bracketDepth(line, from: start)
            return (.hidden, depth > 0 ? .brackets(depth: depth) : nil)
        default:
            let word = rest.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            let isPlain = !word.isEmpty && word.count <= maxBareLength && word.allSatisfy { isBareKeyCharacter($0) || "+.:".contains($0) }
            return (isPlain ? .bare(word) : .hidden, nil)
        }
    }

    /// Opening minus closing brackets and braces from `start`, outside strings and before a
    /// comment. A string the line does not close hides the rest of the line.
    private static func bracketDepth(_ line: [Character], from start: Int) -> Int {
        var depth = 0
        var index = start
        while index < line.count {
            switch line[index] {
            case "\"", "'":
                guard let string = string(line, from: index) else { return depth }
                index = string.next
                continue
            case "#": return depth
            case "[", "{": depth += 1
            case "]", "}": depth -= 1
            default: break
            }
            index += 1
        }
        return depth
    }
}

/// The redacted outline of a TOML file: its table headers and keys as the scanner read
/// them, a value only where its key path is allowlisted, and never a comment.
enum TomlOutline {
    static let notUnderstood = "‹a line that was not understood›"
    static let maxNameBytes = 200

    /// `shown` holds dot-separated key paths (table and key together); `*` is any one
    /// component. A shown value still passes `ConfigRedactor`'s second filter. A value the
    /// scanner did not read as one string or one plain word is never shown.
    static func outline(_ text: String, shown: [String]) -> String {
        let patterns = shown.map { $0.split(separator: ".").map(String.init) }
        let scan = TomlScanner.scan(text)
        var lines: [String] = []
        for item in scan.items {
            switch item {
            case .table(let path, let isArray):
                lines.append((isArray ? "[[" : "[") + name(path) + (isArray ? "]]" : "]"))
            case .pair(let table, let key, let value):
                let isShown = table.map { path in patterns.contains { matches($0, path + key) } } ?? false
                lines.append(name(key) + " = " + (isShown ? shownValue(value, key: key) : ConfigRedactor.redacted))
            case .unknown:
                if lines.last != notUnderstood { lines.append(notUnderstood) }
            }
        }
        if scan.cut { lines.append("… more not shown") }
        return lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
    }

    private static func matches(_ pattern: [String], _ path: [String]) -> Bool {
        pattern.count == path.count && zip(pattern, path).allSatisfy { $0 == "*" || $0 == $1 }
    }

    private static func shownValue(_ value: TomlValue, key: [String]) -> String {
        // A key path the scanner returns has at least one component.
        let last = SupervisorText.line(key[key.count - 1], maxBytes: .max)
        switch value {
        case _ where ConfigRedactor.isSecretName(last): return ConfigRedactor.redacted
        case .string(let text): return "\"" + ConfigRedactor.shownText(text) + "\""
        case .bare(let word): return ConfigRedactor.hideTokens(word)
        case .hidden: return ConfigRedactor.redacted
        }
    }

    /// A key path as it is shown. A component of plain characters is bare, any other is
    /// quoted; each is one clean line with no token in it.
    static func name(_ path: [String]) -> String {
        path.map { component in
            let shown = ConfigRedactor.shownName(component, maxBytes: maxNameBytes)
            return !shown.isEmpty && shown.allSatisfy(TomlScanner.isBareKeyCharacter) ? shown : "\"" + shown + "\""
        }.joined(separator: ".")
    }
}
