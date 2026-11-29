import Foundation

/// The line rules of a config change (spec §15.4). The card shows every changed line as it
/// is, so a changed line may hold nothing shaped like a secret and no hidden character,
/// and in a config file it may only touch editable keys; unchanged lines shown around a
/// change are redacted unless they lie under an editable key.
///
/// This is on top of `ConfigChangePolicy.protectedKeyChanges`, which compares values: a
/// change that only moves or re-indents a protected value, or a file written on one line,
/// is caught here.
enum ConfigChangeLines {
    /// A TOML change may touch at most this many lines (each costs a scan of the file).
    static let maxTomlLines = 200

    static func check(_ target: WritableTarget, old: String, new: String) throws(ConfigChangePolicy.Refusal) {
        let (deleted, inserted) = UnifiedDiff.changed(old: old, new: new)
        let before = UnifiedDiff.lines(old).map(\.text), after = UnifiedDiff.lines(new).map(\.text)
        for line in deleted.map({ before[$0] }) + inserted.map({ after[$0] }) where !isShownExactly(line) {
            throw .sensitive
        }
        switch target.format {
        case .text:
            return
        case .json:
            try checkJson(target, JsonLinePaths.paths(old), lines: deleted)
            try checkJson(target, JsonLinePaths.paths(new), lines: inserted)
        case .toml:
            guard deleted.count + inserted.count <= maxTomlLines else { throw .tooLarge }
            try checkToml(TomlLines(old), lines: deleted)
            try checkToml(TomlLines(new), lines: inserted)
        }
    }

    /// No hidden character (a tab is fine) and nothing the secret filter would change.
    static func isShownExactly(_ line: String) -> Bool {
        !SupervisorText.hasHiddenScalars(line) && ConfigRedactor.redactLine(line) == line
    }

    private static func checkJson(_ target: WritableTarget, _ paths: [[[String]]], lines: [Int]) throws(ConfigChangePolicy.Refusal) {
        for index in lines {
            if let path = paths[index].first(where: { !isEditable($0, target) }) { throw .protectedKey(path.joined(separator: ".")) }
        }
    }

    private static func checkToml(_ file: TomlLines, lines: [Int]) throws(ConfigChangePolicy.Refusal) {
        for index in lines {
            let kind = file.kind(index)
            guard !kind.isEditable else { continue }
            guard let path = kind.path else { throw .invalid(["line \(index + 1) cannot be read as a table, a key or a comment"]) }
            throw .protectedKey(path.joined(separator: "."))
        }
    }

    /// Whether a key path of a JSON target may change. A name directly below the top-level
    /// key (a hook event, a plugin, a server) is not tested for secret words; every key
    /// below it is.
    static func isEditable(_ path: [String], _ target: WritableTarget) -> Bool {
        guard let first = path.first, !path.dropFirst(2).contains(where: ConfigRedactor.isSecretName) else { return false }
        if target.isClaudeSettings { return ConfigChangePolicy.editableSettingsKeys.contains(first) }
        return first == "mcpServers" && (path.count < 3 || !ConfigChangePolicy.protectedServerFields.contains(path[2]))
    }

    // MARK: - Unchanged lines

    /// How the diff draws an unchanged line of `old` (by its index): under an editable key
    /// through the secret filter; any other line of a config file with its keys only; a
    /// line of text through the secret filter. Always one line, cleaned.
    static func shown(_ target: WritableTarget, old: String) -> (Int, String) -> String {
        switch target.format {
        case .text:
            return { _, text in ConfigRedactor.redactLine(oneLine(text)) }
        case .json:
            let paths = JsonLinePaths.paths(old)
            return { index, text in
                paths[index].allSatisfy { isEditable($0, target) }
                    ? ConfigRedactor.redactLine(oneLine(text)) : ConfigRedactor.keysOnly(oneLine(text))
            }
        case .toml:
            let file = TomlLines(old)
            return { index, text in file.kind(index).shown(oneLine(text)) }
        }
    }

    /// The line cleaned, with no line break left in it (a CR becomes a space).
    static func oneLine(_ text: String) -> String {
        SupervisorText.clean(text, maxBytes: ConfigRedactor.maxLineBytes).replacingOccurrences(of: "\n", with: " ")
    }
}

/// The key paths each line of a JSON text touches: every key on it, and every value that is
/// not a container (strings, numbers, literals). Brackets, braces and commas touch none.
/// A scanner, not a parser: on text that is not JSON it still answers, and the validity
/// check refuses that text anyway.
enum JsonLinePaths {
    private enum Frame {
        case object(key: String?, awaitingKey: Bool)
        case array(index: Int)
    }

    /// What ends a number or a literal.
    private static let delimiters: Set<UInt8> = [0x0A, 0x20, 0x09, 0x0D, 0x2C, 0x7D, 0x5D, 0x3A]

    static func paths(_ text: String) -> [[[String]]] {
        let bytes = Array(text.utf8)
        var lines: [[[String]]] = [[]]
        var stack: [Frame] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case 0x0A:
                lines.append([])
            case 0x22:
                let end = stringEnd(bytes, from: index)
                let value = string(bytes[index..<end])
                if case .object(_, true)? = stack.last {
                    stack[stack.count - 1] = .object(key: value, awaitingKey: false)
                }
                lines[lines.count - 1].append(path(stack))
                // A raw line break inside a string (not JSON) still counts as a line.
                lines += Array(repeating: [path(stack)], count: bytes[index..<end].filter { $0 == 0x0A }.count)
                index = end
                continue
            case 0x7B: stack.append(.object(key: nil, awaitingKey: true))
            case 0x5B: stack.append(.array(index: 0))
            case 0x7D, 0x5D: _ = stack.popLast()
            case 0x2C: stack = next(stack)
            case 0x20, 0x09, 0x0D, 0x3A: break
            default:
                lines[lines.count - 1].append(path(stack))
                while index + 1 < bytes.count, !delimiters.contains(bytes[index + 1]) {
                    index += 1
                }
            }
            index += 1
        }
        return lines
    }

    /// After a comma: an object waits for its next key, an array moves to its next element.
    private static func next(_ stack: [Frame]) -> [Frame] {
        switch stack.last {
        case .object?: Array(stack.dropLast()) + [.object(key: nil, awaitingKey: true)]
        case .array(let index)?: Array(stack.dropLast()) + [.array(index: index + 1)]
        case nil: stack
        }
    }

    private static func path(_ stack: [Frame]) -> [String] {
        stack.compactMap { frame in
            switch frame {
            case .object(let key, _): key
            case .array(let index): String(index)
            }
        }
    }

    /// The index just past the string that opens at `start` (or the end of the text).
    private static func stringEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var index = start + 1
        while index < bytes.count, bytes[index] != 0x22 {
            index += bytes[index] == 0x5C ? 2 : 1
        }
        return min(index + 1, bytes.count)
    }

    /// The string's text as JSON reads it; its raw bytes when they do not decode.
    private static func string(_ raw: ArraySlice<UInt8>) -> String {
        (try? JSONDecoder().decode(String.self, from: Data(raw))) ?? String(decoding: raw, as: UTF8.self)
    }
}
