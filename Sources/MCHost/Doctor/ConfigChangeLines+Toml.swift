import Foundation

/// What one line of `~/.codex/config.toml` is, for a config change (`ConfigChangeLines`).
/// Built on `TomlScanner`, which is a scanner and not a parser: a line is read in the light
/// of every line before it (a line inside a string or a list of several lines belongs to
/// the key that opened it).
struct TomlLines {
    enum Kind: Equatable, Sendable {
        case blank, comment
        case table([String])
        /// `path` is nil after a table header that could not be read.
        case pair(path: [String]?, key: [String])
        /// Inside a value of several lines; `opener` is the key path that opened it.
        case continuation(opener: [String]?)
        case unknown

        /// The only lines a proposal may write or remove: a key `features.*` or
        /// `mcp_servers.*.enabled`, the `[features]` header, a blank line or a comment. A line
        /// inside a value of several lines never is.
        var isEditable: Bool {
            switch self {
            case .blank, .comment: true
            case .table(let path): path == ["features"]
            case .pair(let path?, _): Self.isEditable(path)
            case .pair, .continuation, .unknown: false
            }
        }

        static func isEditable(_ path: [String]) -> Bool {
            (path.count == 2 && path[0] == "features") || (path.count == 3 && path[0] == "mcp_servers" && path[2] == "enabled")
        }

        /// The key path the line belongs to, if it can be read.
        var path: [String]? {
            switch self {
            case .table(let path): path
            case .pair(let path, _), .continuation(let path): path
            case .blank, .comment, .unknown: nil
            }
        }

        /// The line as an unchanged line of the diff draws it: an editable one through the
        /// secret filter, any other key with its name only, a comment or a line inside a
        /// value as a placeholder.
        func shown(_ line: String) -> String {
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            switch self {
            case .blank: return ""
            case _ where isEditable && self != .comment: return ConfigRedactor.redactLine(line)
            case .table: return ConfigRedactor.redactLine(line)
            case .comment: return indent + "# " + ConfigRedactor.redacted
            case .pair(_, let key): return indent + ConfigRedactor.shownName(key.joined(separator: ".")) + " = " + ConfigRedactor.redacted
            case .continuation, .unknown: return indent + ConfigRedactor.redacted
            }
        }
    }

    /// A key no config file holds, put after a line to learn whether a value is still open there.
    static let probe = "__octopod_probe__"

    let lines: [String]
    /// The whole file as the scanner reads it.
    let scan: TomlScan
    /// The scanner read the whole file and no value is still open at its end.
    let endsClosed: Bool

    init(_ text: String) {
        lines = UnifiedDiff.lines(text).map(\.text)
        scan = TomlScanner.scan(text)
        let probed = TomlScanner.scan(lines.joined(separator: "\n") + "\n" + Self.probe + " = 0")
        guard case .pair(_, [Self.probe], _)? = probed.items.last else {
            endsClosed = false
            return
        }
        endsClosed = !probed.cut
    }

    func kind(_ index: Int) -> Kind {
        let before = text(upTo: index)
        let probed = TomlScanner.scan(joined(before, Self.probe + " = 0"))
        guard case .pair(_, [Self.probe], _)? = probed.items.last else {
            return .continuation(opener: TomlScanner.scan(before).items.compactMap(Self.pairPath).last.flatMap { $0 })
        }
        let trimmed = lines[index].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if trimmed.isEmpty { return .blank }
        if trimmed.hasPrefix("#") { return .comment }
        let earlier = TomlScanner.scan(before).items.count
        let scan = TomlScanner.scan(joined(before, lines[index]))
        guard scan.items.count > earlier, let item = scan.items.last else { return .unknown }
        switch item {
        case .table(let path, _): return .table(path)
        case .pair(let table, let key, _): return .pair(path: table.map { $0 + key }, key: key)
        case .unknown: return .unknown
        }
    }

    private func text(upTo index: Int) -> String {
        lines[..<index].joined(separator: "\n")
    }

    private func joined(_ before: String, _ line: String) -> String {
        before.isEmpty ? line : before + "\n" + line
    }

    /// The key path of a key line (nil inside it after an unreadable table header); nil for any other item.
    private static func pairPath(_ item: TomlScan.Item) -> [String]?? {
        guard case .pair(let table, let key, _) = item else { return nil }
        return .some(table.map { $0 + key })
    }
}
