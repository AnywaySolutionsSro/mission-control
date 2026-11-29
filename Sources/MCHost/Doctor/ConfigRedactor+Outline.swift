import Foundation
import MCProtocol

/// The first filter: a structured file as an outline whose values come from an allowlist.
extension ConfigRedactor {
    // MARK: - Outline

    /// One step of a key path: an object's key or a list's index.
    private enum Part {
        case key(String)
        case index(Int)
    }

    /// The key paths of one outline whose values are shown, and how.
    private struct Shown {
        let values: [[String]]
        let rules: [[String]]
        let firstWords: [[String]]

        static func patterns(_ paths: [String]) -> [[String]] {
            paths.map { $0.split(separator: ".").map(String.init) }
        }
    }

    /// A JSON value as lines of `key.path: value`, one per scalar, with an object's scalars
    /// before its containers, each in name order. At most `maxOutlineLines`. A value is
    /// shown when its own key does not look secret and its key path (dot-separated; `*` is
    /// any one key or index) matches:
    /// - one of `shown`: the value, as far as it passes `redact`;
    /// - one of `rules`: a permission rule's tool and the first word of what it covers
    ///   (`ruleSummary`), never the free-form command;
    /// - one of `firstWords`: a command's first word (`firstWord`).
    static func outline(json: JSONValue, shown: [String], rules: [String] = [], firstWords: [String] = []) -> String {
        let patterns = Shown(values: Shown.patterns(shown), rules: Shown.patterns(rules), firstWords: Shown.patterns(firstWords))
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

    private static func walk(_ value: JSONValue, path: [Part], patterns: Shown, into lines: inout [String]) {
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
            lines.append((path.isEmpty ? "(value)" : label(path)) + ": " + leaf(value, path: path, patterns: patterns))
        }
    }

    /// A scalar, or a container that is empty or too deep to open, as the outline shows it.
    private static func leaf(_ value: JSONValue, path: [Part], patterns: Shown) -> String {
        guard !isSecretName(SupervisorText.line(lastKey(of: path), maxBytes: .max)) else { return hidden(value) }
        if patterns.values.contains(where: { matches($0, path) }) { return text(of: value) }
        guard case .string(let text) = value else { return hidden(value) }
        if patterns.rules.contains(where: { matches($0, path) }) { return "\"" + ruleSummary(text) + "\"" }
        return patterns.firstWords.contains { matches($0, path) } ? "\"" + firstWord(text) + "\"" : hidden(value)
    }

    // MARK: - Summaries

    /// A permission rule as its tool and the first word of what it covers: `Bash(mysql …)`.
    /// The rest of a rule is a free-form command and is never shown. A rule that does not
    /// read as `Tool` or `Tool(…)` is "…".
    static func ruleSummary(_ rule: String) -> String {
        let line = SupervisorText.line(rule, maxBytes: maxLineBytes)
        let tool = String(line.prefix { $0 != "(" })
        guard !tool.isEmpty, tool.count <= maxWordLength, tool.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return "…" }
        guard tool.count < line.count else { return hideTokens(tool) }
        let inside = line.dropFirst(tool.count + 1)
        return hideTokens(tool) + "(" + firstWord(String(inside.hasSuffix(")") ? inside.dropLast() : inside)) + ")"
    }

    /// The first word of a command up to a colon, then " …" when more follows; "…" alone
    /// when that word is not a plain program name or path (an assignment, a quote, a flag
    /// with a value, anything long).
    static func firstWord(_ command: String) -> String {
        let words = SupervisorText.line(command, maxBytes: maxLineBytes).split(separator: " ")
        let first = words.prefix(1).joined()
        let word = first.prefix { $0 != ":" }
        guard !word.isEmpty, word.count <= maxWordLength, word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_./~*+-".contains($0)) })
        else { return "…" }
        return hideTokens(String(word)) + (words.count > 1 || word.count < first.count ? " …" : "")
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
