import Foundation

/// The rules of a change to `~/.codex/config.toml` (spec §15.4). `TomlScanner` is a scanner,
/// not a parser, so every rule is one it can check without being fooled, and anything it
/// cannot read is refused:
///
/// - both the file and the result must scan to the end with no value left open;
/// - each line removed or added is a blank line, a comment without quotes, the `[features]`
///   header, or `name = true` / `name = false` (with such a comment), and reads as a key
///   `features.*` or `mcp_servers.*.enabled` (`TomlLines.Kind.isEditable`);
/// - every other key keeps its full path and its value, in order: moving a table header
///   that re-parents a key is a change to that key;
/// - `mcp_servers.*.enabled` only turns a server off (set to `false`, or a `true` removed).
enum ConfigChangeToml {
    /// A TOML change may touch at most this many lines (each costs a scan of the file).
    static let maxLines = 200

    private static let shape = try! NSRegularExpression(
        pattern: #"^[ \t]*(|#[^'"]*|\[features\][ \t]*(#[^'"]*)?|[A-Za-z0-9_-]+[ \t]*=[ \t]*(true|false)[ \t]*(#[^'"]*)?)$"#)

    static func check(old: String, new: String) throws(ConfigChangePolicy.Refusal) {
        let before = TomlLines(old), after = TomlLines(new)
        guard before.endsClosed, after.endsClosed else { throw .invalid(["the file ends inside a value, or is too long to read"]) }
        guard !hasUnknownLine(before.scan) else { throw .invalid(["the file has a line that cannot be read as a table, a key or a comment"]) }
        guard !saysTwice(after.scan) else { throw .invalid(["a key or the features are set twice"]) }
        let (deleted, inserted) = UnifiedDiff.changed(old: old, new: new)
        guard deleted.count + inserted.count <= maxLines else { throw .tooLarge }
        try checkLines(before, deleted)
        try checkLines(after, inserted)
        try checkOtherKeys(before.scan, after.scan)
        try checkServerSwitches(before.scan, after.scan)
    }

    private static func hasUnknownLine(_ scan: TomlScan) -> Bool {
        scan.items.contains { if case .unknown = $0 { true } else { false } }
    }

    /// A key path said twice, a second `[features]` header, or that header beside a
    /// `features` key or a dotted `features.*` key written outside it.
    static func saysTwice(_ scan: TomlScan) -> Bool {
        var paths = Set<[String]>()
        var headers = 0
        var outside = false
        for item in scan.items {
            switch item {
            case .table(let path, _):
                headers += path == ["features"] ? 1 : 0
            case .pair(let table, let key, _):
                let path = fullPath(table, key)
                outside = outside || (table != ["features"] && path.first == "features")
                if !paths.insert(path).inserted { return true }
            case .unknown:
                break
            }
        }
        return headers > 1 || (headers == 1 && outside)
    }

    /// A key's full path; a key after a table header that could not be read is under "?".
    private static func fullPath(_ table: [String]?, _ key: [String]) -> [String] {
        (table ?? ["?"]) + key
    }

    static func hasShape(_ line: String) -> Bool {
        shape.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    private static func checkLines(_ file: TomlLines, _ indexes: [Int]) throws(ConfigChangePolicy.Refusal) {
        for index in indexes {
            let kind = file.kind(index)
            if kind.isEditable, hasShape(file.lines[index]) { continue }
            if kind.isEditable { throw .invalid(["line \(index + 1): a feature or a server switch is set to true or false only"]) }
            // An unreadable line is refused before (the file's, here; the result's, by its check).
            throw .protectedKey((kind.path ?? ["?"]).joined(separator: "."))
        }
    }

    /// A key's full path and value, for every key that is not editable; an unreadable
    /// table's keys under "?".
    private static func otherKeys(_ scan: TomlScan) -> [(path: [String], value: TomlValue)] {
        scan.items.compactMap { item in
            guard case .pair(let table, let key, let value) = item else { return nil }
            let path = fullPath(table, key)
            return TomlLines.Kind.isEditable(path) ? nil : (path, value)
        }
    }

    private static func checkOtherKeys(_ old: TomlScan, _ new: TomlScan) throws(ConfigChangePolicy.Refusal) {
        let before = otherKeys(old), after = otherKeys(new)
        for index in 0..<max(before.count, after.count) {
            let left = index < before.count ? before[index] : nil, right = index < after.count ? after[index] : nil
            guard left?.path != right?.path || left?.value != right?.value else { continue }
            throw .protectedKey((left ?? right)!.path.joined(separator: "."))
        }
    }

    private static func switches(_ scan: TomlScan) -> [[String]: TomlValue] {
        Dictionary(scan.pairs.filter { $0.path.count == 3 && $0.path[0] == "mcp_servers" && $0.path[2] == "enabled" }.map { ($0.path, $0.value) },
                   uniquingKeysWith: { _, last in last })
    }

    private static func checkServerSwitches(_ old: TomlScan, _ new: TomlScan) throws(ConfigChangePolicy.Refusal) {
        let before = switches(old), after = switches(new)
        for path in Set(before.keys).union(after.keys).sorted(by: { $0.joined() < $1.joined() }) {
            let left = before[path], right = after[path]
            let off = TomlValue.bare("false")
            guard left == right || right == off || (right == nil && left != off) else {
                throw .protectedKey(path.joined(separator: "."))
            }
        }
    }
}
