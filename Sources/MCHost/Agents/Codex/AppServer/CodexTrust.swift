import Foundation
import MCProtocol

/// Whether Codex trusts a folder (spec §7.3, §13). Reads only, and never the file system:
/// the caller passes what Codex reported (`config/read`) or the text of its config file.
///
/// Codex records trust per folder in the `projects` table of its config. Anything that
/// cannot be read is untrusted: an untrusted folder only costs approvals, while a folder
/// wrongly taken as trusted would be loaded writable, and Codex then records the trust in
/// the user's config by itself.
///
/// Two readings, on purpose:
/// - `level` is the design's rule: the nearest entry for the folder or one of its parents.
///   It is for showing and for a first guess. It is **not** a gate for a writable load: it
///   does not look at which config layer an entry came from.
/// - `recordsTrust` is what a session loads a thread writable by: an entry for the folder
///   itself, byte for byte, in the user's own config layer. Codex looks the folder itself
///   up first, so such an entry is enough whatever else Codex also accepts. Whether a
///   parent's entry is enough is Codex's own rule (it resolves the Git repository's root),
///   which this code does not repeat.
public enum CodexTrust {
    public enum Level: Sendable, Equatable {
        case trusted, untrusted
    }

    /// A config text longer than this is not read.
    static let maxConfigBytes = 1 << 20
    /// A folder path longer than this is not compared.
    static let maxPathBytes = 4_096
    static let trustedValue = "trusted"
    static let trustKey = "trust_level"
    private static let tablePrefix = "[projects."
    /// `ConfigLayerSource.type` of the user's own config file.
    static let userLayer = "user"

    /// From the user's `config.toml`, as read by the caller (at most 1 MiB; `nil` or longer
    /// reads as untrusted). A bounded line scan for `[projects."<path>"]` tables, the form
    /// Codex writes. Any other spelling of the same table is not recognised, and nothing
    /// inside a multi-line string is read.
    public static func level(cwd: String, configText: String?) -> Level {
        guard let configText, configText.utf8.count <= maxConfigBytes else { return .untrusted }
        var entries: [String: String] = [:]
        var table: String?
        for raw in plainLines(configText) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                table = tablePath(line)
            } else if let table, let value = trustValue(line) {
                entries[table] = value
            }
        }
        return decide(cwd: cwd, entries: entries)
    }

    /// From the result of `config/read`: `config.projects[<path>].trust_level`. `nil` when
    /// the result has no `config` object, so nothing can be said. A missing or null
    /// `projects` table means no folder is trusted. Not a gate for a writable load: use
    /// `recordsTrust`.
    public static func level(cwd: String, configRead: JSONValue) -> Level? {
        guard case .object(let config)? = configRead["config"] else { return nil }
        guard case .object(let projects)? = config["projects"] else { return .untrusted }
        let entries = projects.compactMapValues { WireField.string($0, trustKey) }
        return decide(cwd: cwd, entries: entries)
    }

    /// True when the `config/read` result (read with its layers) shows that the user's own
    /// config records this very folder as trusted. All of these must hold:
    /// - `cwd` is a plain absolute path, written the way `normalized` writes it;
    /// - a layer of type `user` (the user's `config.toml`) that is not disabled has a
    ///   `projects` entry whose key is byte-equal to `cwd` and says `trusted`. A project's own
    ///   `.codex/config.toml`, a session flag or any other layer never counts: a repository
    ///   must not be able to declare itself trusted;
    /// - the merged `config.projects` has that same entry, so no layer overrides it;
    /// - no other spelling of the folder (`/a/`, `//a`), in the merged table or in a user
    ///   layer, says anything but `trusted`. Other spellings can only veto.
    static func recordsTrust(cwd: String, configRead: JSONValue) -> Bool {
        guard normalized(cwd) == cwd, case .object(let merged)? = configRead["config"]?["projects"],
              let layers = WireField.array(configRead, "layers")
        else { return false }
        let userTables = layers.compactMap { layer -> [String: JSONValue]? in
            guard WireField.string(layer["name"], "type") == userLayer, WireField.value(layer, "disabledReason") == nil,
                  case .object(let projects)? = layer["config"]?["projects"]
            else { return nil }
            return projects
        }
        let says: ([String: JSONValue]) -> Bool = { WireField.string($0[cwd], trustKey) == trustedValue }
        let vetoes: ([String: JSONValue]) -> Bool = { table in
            table.contains { normalized($0.key) == cwd && WireField.string($0.value, trustKey) != trustedValue }
        }
        return says(merged) && userTables.contains(where: says) && !vetoes(merged) && !userTables.contains(where: vetoes)
    }

    /// The nearest entry for `cwd` or a parent decides; several spellings of that nearest
    /// folder must all say `trusted`. No entry, or a `cwd` that is not a plain absolute
    /// path, is untrusted. Paths are compared as written: the caller passes the folder the
    /// way Codex names it (its real path).
    static func decide(cwd: String, entries: [String: String]) -> Level {
        guard let folder = normalized(cwd) else { return .untrusted }
        var nearest = -1
        var values: [String] = []
        for (path, value) in entries {
            guard let root = normalized(path), folder == root || root == "/" || folder.hasPrefix(root + "/") else { continue }
            if root.utf8.count > nearest {
                nearest = root.utf8.count
                values = [value]
            } else if root.utf8.count == nearest {
                values.append(value)
            }
        }
        return !values.isEmpty && values.allSatisfy { $0 == trustedValue } ? .trusted : .untrusted
    }

    /// An absolute path without `.` or `..` parts and without a trailing slash, else `nil`.
    static func normalized(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= maxPathBytes else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return "/" + parts.joined(separator: "/")
    }

    // MARK: The config file

    /// The lines of `text` that are outside its multi-line strings (`"""` and `'''`). A
    /// line on which one opens, runs or closes is left out: what a string holds is not config.
    static func plainLines(_ text: String) -> [String] {
        var lines: [String] = []
        // The quote of the multi-line string the scan is inside.
        var open: Character?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = Array(raw)
            var position = 0
            var plain = open == nil
            while position < line.count {
                if let quote = open {
                    guard let end = closing(quote, in: line, from: position) else { break }
                    open = nil
                    position = end
                } else {
                    guard let start = opening(in: line, from: position) else { break }
                    open = start.quote
                    position = start.after
                    plain = false
                }
            }
            if plain { lines.append(String(raw)) }
        }
        return lines
    }

    /// Where a multi-line string opens in `line` at or after `from`, outside its one-line
    /// strings and its comment: the quote, and the index after the three of them.
    private static func opening(in line: [Character], from: Int) -> (quote: Character, after: Int)? {
        var quote: Character?
        var escaped = false
        for index in from..<line.count {
            let character = line[index]
            if let single = quote {
                if escaped {
                    escaped = false
                } else if character == "\\", single == "\"" {
                    escaped = true
                } else if character == single {
                    quote = nil
                }
            } else if character == "#" {
                return nil
            } else if character == "\"" || character == "'" {
                if index + 2 < line.count, line[index + 1] == character, line[index + 2] == character {
                    return (character, index + 3)
                }
                quote = character
            }
        }
        return nil
    }

    /// The index after the three quotes that close a multi-line string, at or after `from`.
    /// In a basic string (`"""`) a backslash escapes the character after it.
    private static func closing(_ quote: Character, in line: [Character], from: Int) -> Int? {
        var escaped = false
        var index = from
        while index + 2 < line.count {
            let character = line[index]
            if escaped {
                escaped = false
            } else if character == "\\", quote == "\"" {
                escaped = true
            } else if character == quote, line[index + 1] == quote, line[index + 2] == quote {
                return index + 3
            }
            index += 1
        }
        return nil
    }

    /// The path of a `[projects."<path>"]` or `[projects.'<path>']` header; `nil` for any
    /// other table, which ends the one before it.
    private static func tablePath(_ line: String) -> String? {
        let header = withoutComment(line)
        guard header.hasPrefix(tablePrefix), header.hasSuffix("]") else { return nil }
        return unquoted(String(header.dropFirst(tablePrefix.count).dropLast()))
    }

    /// The value of a `trust_level = "<value>"` line, else `nil`.
    private static func trustValue(_ line: String) -> String? {
        guard line.hasPrefix(trustKey) else { return nil }
        let rest = line.dropFirst(trustKey.count).trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("=") else { return nil }
        return unquoted(withoutComment(rest.dropFirst().trimmingCharacters(in: .whitespaces)))
    }

    /// A TOML string's content. A basic string may escape `\\` and `\"`; any other escape
    /// is not read, and neither is a quote inside a string.
    private static func unquoted(_ text: String) -> String? {
        guard text.count >= 2, let quote = text.first, quote == text.last, quote == "\"" || quote == "'" else { return nil }
        let body = text.dropFirst().dropLast()
        guard quote == "\"" else { return body.contains("'") ? nil : String(body) }
        var result = ""
        var escaped = false
        for character in body {
            if escaped {
                guard character == "\\" || character == "\"" else { return nil }
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                return nil
            } else {
                result.append(character)
            }
        }
        return escaped ? nil : result
    }

    /// The line up to a `#` that is outside its strings, trimmed.
    private static func withoutComment(_ line: String) -> String {
        var quote: Character?
        var escaped = false
        var end = line.endIndex
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if escaped {
                    escaped = false
                } else if character == "\\", open == "\"" {
                    escaped = true
                } else if character == open {
                    quote = nil
                }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#" {
                end = index
                break
            }
        }
        return line[..<end].trimmingCharacters(in: .whitespaces)
    }
}
