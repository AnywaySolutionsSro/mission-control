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

    /// The members of a Bash input the card accounts for. `description` is the agent's note
    /// and changes nothing that runs; the other three are shown when they are set.
    static let bashMembers: Set<String> = ["command", "description", "timeout", "run_in_background", "dangerouslyDisableSandbox"]
    static let backgroundNote = "· in background"
    /// What separates a command from its notes.
    static let noteGap = "  "
    /// Milliseconds past this are shown as written, not as seconds.
    static let maxExactSeconds = 9_007_199_254_740_992.0
    static let unsandboxedNote = "· sandbox disabled"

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

    /// The Bash command with a suffix for each member that changes how it runs (in the
    /// background, a timeout, the sandbox off), as in `npm test  · in background · timeout
    /// 600 s`; for an edit tool "Path: <resolved target>" on
    /// its own line, then each other input field; otherwise the tool input as compact JSON.
    /// Cut to `maxDetailBytes`.
    public static func detail(toolName: String, input: JSONValue) -> Detail {
        let text: String
        if toolName == "Bash", let command = input["command"]?.stringValue {
            // On the command's own line: a card stays one line when its command is.
            let notes = bashNotes(input)
            text = notes.isEmpty ? command : command + noteGap + notes.joined(separator: " ")
        } else if let field = editTargets[toolName] {
            text = editDetail(input, pathField: field)
        } else {
            text = compactJSON(input)
        }
        let cut = truncate(text, maxBytes: maxDetailBytes)
        return Detail(text: cut, truncated: cut != text)
    }

    /// One note per Bash member that changes how the command runs. `false` and absent are the
    /// defaults and say nothing; any other value is shown, as written when it is not `true`.
    private static func bashNotes(_ input: JSONValue) -> [String] {
        var notes: [String] = []
        if let background = set(input["run_in_background"]) {
            notes.append(background == .bool(true) ? backgroundNote : "· run_in_background: " + compactJSON(background))
        }
        if let timeout = input["timeout"], timeout != .null {
            notes.append("· timeout " + duration(timeout))
        }
        if let unsandboxed = set(input["dangerouslyDisableSandbox"]) {
            notes.append(unsandboxed == .bool(true) ? unsandboxedNote : "· dangerouslyDisableSandbox: " + compactJSON(unsandboxed))
        }
        return notes
    }

    /// A timeout in milliseconds as whole seconds when it is that (`600 s`), else as written
    /// (`1500 ms`, and a value that is no number as its JSON).
    private static func duration(_ timeout: JSONValue) -> String {
        guard case .number(let milliseconds) = timeout, milliseconds.isFinite, abs(milliseconds) < maxExactSeconds,
              milliseconds.truncatingRemainder(dividingBy: 1_000) == 0
        else { return compactJSON(timeout) + " ms" }
        return String(Int64(milliseconds / 1_000)) + " s"
    }

    /// A flag's value unless it is absent, null or `false`.
    private static func set(_ flag: JSONValue?) -> JSONValue? {
        flag == .null || flag == .bool(false) ? nil : flag
    }

    /// False when the input holds a member the detail neither shows nor accounts for: an
    /// allow would send it back unseen, so such a request can only be denied. Only Bash has
    /// such members: every other detail shows the whole input.
    public static func showsWholeInput(toolName: String, input: JSONValue) -> Bool {
        guard toolName == "Bash", case .object(let members) = input, members["command"]?.stringValue != nil else { return true }
        return members.keys.allSatisfy(bashMembers.contains)
    }

    /// True for a Bash call that asks to run outside the sandbox (anything but an absent,
    /// null or `false` flag): never a rule's to allow.
    public static func disablesSandbox(toolName: String, input: JSONValue) -> Bool {
        toolName == "Bash" && set(input["dangerouslyDisableSandbox"]) != nil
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
