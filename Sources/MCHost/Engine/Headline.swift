import Foundation
import MCCore
import MCProtocol

/// The one-line summary of a permission request shown on cards, the phone push text, and
/// the capped detail shown on the card.
public enum Headline {
    public static let maxLength = 120
    /// Detail is raw (the UI reveals hidden characters) and capped at the rules engine's
    /// command cap. A cut detail is flagged, and the card then never offers Approve.
    public static let maxDetailBytes = 16_384
    /// Shown instead of an edit target the rules engine cannot resolve.
    public static let unresolvable = "(unresolvable)"
    /// The tools that write a file, and the input field naming it.
    static let editTargets: [String: String] = [
        "Edit": "file_path", "Write": "file_path", "MultiEdit": "file_path", "NotebookEdit": "notebook_path",
    ]

    /// The detail shown on a card and whether it was cut to `maxDetailBytes`.
    public struct Detail: Equatable, Sendable {
        public let text: String
        public let truncated: Bool

        public init(text: String, truncated: Bool) {
            self.text = text
            self.truncated = truncated
        }
    }
    /// Summaries are cut before sanitising so a huge input costs little.
    private static let maxSummaryScan = 1_024
    private static let ellipsis = "…"

    private static let summaryFields: [String: String] = [
        "Bash": "command",
        "Edit": "file_path", "Write": "file_path", "MultiEdit": "file_path", "Read": "file_path",
        "NotebookEdit": "notebook_path",
        "WebFetch": "url",
        "WebSearch": "query",
    ]

    /// "<project> · <tool>: <summary>", plain text, at most `maxLength` characters.
    /// For an edit tool the summary is the resolved target path (see `editTarget`).
    public static func make(toolName: String, input: JSONValue, project: String) -> String {
        var text = project + " · " + toolName
        if let field = editTargets[toolName] {
            text += ": " + String(editTarget(input[field]?.stringValue).prefix(maxSummaryScan))
        } else if let field = summaryFields[toolName], let summary = input[field]?.stringValue {
            text += ": " + String(summary.prefix(maxSummaryScan))
        }
        return TextSanitizer.plain(text, maxLength: maxLength)
    }

    /// The absolute path an edit will write, resolved like the rules engine does (symlinks
    /// followed, `..` applied), or `unresolvable`.
    static func editTarget(_ path: String?) -> String {
        path.flatMap(RuleEngine.resolvedPath) ?? unresolvable
    }

    /// The ntfy push: "<project> · <tool> needs you". Never any tool input.
    public static func notification(toolName: String, project: String) -> String {
        TextSanitizer.plain(project + " · " + toolName + " needs you", maxLength: maxLength)
    }

    /// The Bash command; for an edit tool "Path: <resolved target>" on its own line, then
    /// each other input field; otherwise the tool input as compact JSON. Cut to `maxDetailBytes`.
    public static func detail(toolName: String, input: JSONValue) -> Detail {
        let text: String
        if toolName == "Bash", let command = input["command"]?.stringValue {
            text = command
        } else if let field = editTargets[toolName] {
            text = editDetail(input, pathField: field)
        } else {
            text = compactJSON(input)
        }
        let cut = truncate(text, maxBytes: maxDetailBytes)
        return Detail(text: cut, truncated: cut != text)
    }

    /// "Path: …", then every other field in key order: a string as `key:` and its text on
    /// the following lines, anything else as `key: <JSON>`.
    private static func editDetail(_ input: JSONValue, pathField: String) -> String {
        var lines = ["Path: " + editTarget(input[pathField]?.stringValue)]
        guard case .object(let fields) = input else {
            return (lines + [compactJSON(input)]).joined(separator: "\n")
        }
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) where key != pathField {
            if let text = value.stringValue {
                lines += [key + ":", text]
            } else {
                lines.append(key + ": " + compactJSON(value))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func compactJSON(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// `text` unchanged when it fits `maxBytes` UTF-8 bytes; otherwise cut on a Unicode
    /// scalar boundary so that, with "…" appended, it fits.
    public static func truncate(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let budget = maxBytes - ellipsis.utf8.count
        var kept = String.UnicodeScalarView()
        var used = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            guard used + size <= budget else { break }
            kept.append(scalar)
            used += size
        }
        return String(kept) + ellipsis
    }
}
