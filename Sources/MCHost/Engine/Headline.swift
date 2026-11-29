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
    /// and changes nothing that runs; the other three become notes when they are set.
    static let bashMembers: Set<String> = ["command", "description", "timeout", "run_in_background", "dangerouslyDisableSandbox"]
    static let backgroundNote = "in background"
    static let unsandboxedNote = "sandbox disabled"
    static let timeoutNote = "timeout "
    /// The note of a member whose value is not of its kind. Such a request is deny-only.
    static let unreadableNote = ": unreadable"
    /// Milliseconds past this are shown as written, not as seconds.
    static let maxExactSeconds = 9_007_199_254_740_992.0
    /// Characters a card could draw like the mark before a note: the middle dot and the
    /// bullets. A command that carries notes and holds one of these is deny-only, so text in
    /// a command never reads as a note of its own.
    static let noteMarkers: Set<Unicode.Scalar> = [
        "\u{B7}", "\u{2022}", "\u{2023}", "\u{2027}", "\u{2043}", "\u{204C}", "\u{204D}", "\u{2219}", "\u{22C5}",
        "\u{25AA}", "\u{25AB}", "\u{25CF}", "\u{25CB}", "\u{25E6}", "\u{25FE}", "\u{25FD}", "\u{30FB}", "\u{FF65}",
    ]

    /// The detail shown on a card, whether it was cut to `maxDetailBytes`, and what else the
    /// request asks that the detail's text does not say.
    public struct Detail: Equatable, Sendable {
        public let text: String
        public let truncated: Bool
        /// For Bash: what changes how the command runs ("in background", "timeout 600 s",
        /// "sandbox disabled"). Octopod's own words and a number, never the agent's text.
        /// Kept apart from `text`, so nothing a command says can pass for one.
        public let notes: [String]

        public init(text: String, truncated: Bool, notes: [String] = []) {
            self.text = text
            self.truncated = truncated
            self.notes = notes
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

    /// The Bash command, with its notes apart (`Detail.notes`); for an edit tool
    /// "Path: <resolved target>" on its own line, then each other input field; otherwise the
    /// tool input as compact JSON. Cut to `maxDetailBytes`.
    public static func detail(toolName: String, input: JSONValue) -> Detail {
        let text: String
        var notes: [String] = []
        if toolName == "Bash", let command = input["command"]?.stringValue {
            text = command
            notes = bashNotes(input).notes
        } else if let field = editTargets[toolName] {
            text = editDetail(input, pathField: field)
        } else {
            text = compactJSON(input)
        }
        let cut = truncate(text, maxBytes: maxDetailBytes)
        return Detail(text: cut, truncated: cut != text, notes: notes)
    }

    /// One note per Bash member that changes how the command runs, and whether every such
    /// member could be read. `false`, null and absent are the defaults and say nothing.
    private static func bashNotes(_ input: JSONValue) -> (notes: [String], readable: Bool) {
        var notes: [String] = []
        var readable = true
        func flag(_ member: String, _ note: String) {
            switch input[member] {
            case nil, .null?, .bool(false)?: return
            case .bool(true)?: notes.append(note)
            default:
                notes.append(member + unreadableNote)
                readable = false
            }
        }
        flag("run_in_background", backgroundNote)
        switch input["timeout"] {
        case nil, .null?: break
        case .number(let milliseconds)? where milliseconds.isFinite: notes.append(timeoutNote + duration(milliseconds))
        default:
            notes.append("timeout" + unreadableNote)
            readable = false
        }
        flag("dangerouslyDisableSandbox", unsandboxedNote)
        return (notes, readable)
    }

    /// Milliseconds as whole seconds when they are that (`600 s`), else as written (`1500 ms`).
    private static func duration(_ milliseconds: Double) -> String {
        guard abs(milliseconds) < maxExactSeconds, milliseconds.truncatingRemainder(dividingBy: 1_000) == 0 else {
            return compactJSON(.number(milliseconds)) + " ms"
        }
        return String(Int64(milliseconds / 1_000)) + " s"
    }

    /// False when an allow would send back something the card does not show truly, so the
    /// request can only be denied. Only Bash has such cases (every other detail shows the
    /// whole input):
    /// - a member outside `bashMembers`;
    /// - a member that changes how the command runs with a value that is not of its kind;
    /// - a command that carries notes and itself holds a note marker (`noteMarkers`).
    public static func showsWholeInput(toolName: String, input: JSONValue) -> Bool {
        guard toolName == "Bash", case .object(let members) = input, let command = members["command"]?.stringValue else {
            return true
        }
        let (notes, readable) = bashNotes(input)
        guard readable, members.keys.allSatisfy(bashMembers.contains) else { return false }
        return notes.isEmpty || !command.unicodeScalars.contains(where: noteMarkers.contains)
    }

    /// True for a Bash call that asks to run outside the sandbox (anything but an absent,
    /// null or `false` flag): never a rule's to allow.
    public static func disablesSandbox(toolName: String, input: JSONValue) -> Bool {
        guard toolName == "Bash", let flag = input["dangerouslyDisableSandbox"] else { return false }
        return flag != .null && flag != .bool(false)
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
