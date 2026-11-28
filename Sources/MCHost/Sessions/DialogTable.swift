import Foundation

/// What the host does on a recognised dialog.
public enum DialogAction: Sendable, Equatable {
    /// Moves the selection down until `option` is the one selected line, then presses Enter.
    /// Enter is never pressed while anything else is selected.
    case choose(String)
    /// Presses these keys.
    case press([TmuxKey])
}

/// Who may answer a dialog.
public enum DialogAnswerer: Sendable, Equatable {
    /// The host, while the session is launching: the answer only confirms what the user
    /// already asked for.
    case host
    /// The host, and only in a session the user started in bypass mode.
    case hostInBypassSessions
    /// Nobody but the user: the answer grants something (`DialogWatcher.answerTrust`).
    case user
}

/// One known full-screen prompt of the Claude Code TUI that hooks do not cover.
public struct DialogPattern: Sendable, Equatable {
    public let id: String
    /// Every marker must equal a whole line of the screen, once borders, the selection
    /// pointer and option numbers are stripped (`PaneScreen`). Exact text, never a substring.
    /// The first is the dialog's title: the dialog is everything from its last occurrence
    /// to the bottom of the pane.
    public let markers: [String]
    public let action: DialogAction
    public let answeredBy: DialogAnswerer
}

/// The dialogs the host knows, for the Claude Code version they were read from. A screen
/// that matches none of them gets no keys.
public enum DialogTable {
    /// The Claude Code release these texts and key paths were taken from.
    public static let version = "claude-code 2.1.332"
    /// A dialog is at most this many lines, title to last line.
    public static let maxDialogLines = 24

    static let trustYes = "Yes, I trust this folder"
    static let trustNo = "No, exit"

    /// First run in a folder. Trusting it lets the folder's own `.claude/settings.json`
    /// hooks, `.mcp.json` servers and permission rules run, outside Mission Control's
    /// approvals: the host never answers it. "No, exit" is listed first and focused.
    public static let trustFolder = DialogPattern(
        id: "trust-folder", markers: ["Accessing workspace:", trustYes], action: .choose(trustYes), answeredBy: .user)

    public static let patterns: [DialogPattern] = [
        trustFolder,
        // Launching in bypass mode, which the user picked for this session. "No, exit" is
        // listed first and focused.
        DialogPattern(
            id: "bypass-permissions",
            markers: ["WARNING: Claude Code running in Bypass Permissions mode", "Yes, I accept"],
            action: .choose("Yes, I accept"), answeredBy: .hostInBypassSessions
        ),
        // Escape is the dialog's own "keep browser tools off".
        DialogPattern(
            id: "chrome-extension",
            markers: ["Claude in Chrome extension detected"],
            action: .press([.escape]), answeredBy: .host
        ),
        // Resuming a long idle conversation: the user asked to resume it.
        DialogPattern(
            id: "resume-conversation",
            markers: ["Resume this conversation?", "Start a new conversation"],
            action: .choose("Resume"), answeredBy: .host
        ),
    ]

    /// Footer text of a screen that is Claude at work or at its prompt: not stuck. Claude
    /// Code 2.1.332 shows its permission mode at the prompt as `<mode> on` (read from its
    /// mode table: manual mode, accept edits, plan mode, bypass permissions, auto mode,
    /// don't ask); `manual mode on` was seen live (V1), the others are the same template.
    public static let busyMarkers = [
        workingMarker, "? for shortcuts", "manual mode on", "accept edits on", "plan mode on",
        "bypass permissions on", "auto mode on", "don't ask on",
    ]
    /// Shown only while Claude works on a turn.
    public static let workingMarker = "esc to interrupt"
}

/// A captured pane, line by line, normalised for matching against `DialogTable`.
struct PaneScreen: Equatable {
    struct Line: Equatable {
        let text: String
        let selected: Bool
        /// The line carried an option number (`2. `) after the pointer or at its start.
        let numbered: Bool

        init(text: String, selected: Bool, numbered: Bool = false) {
            self.text = text
            self.selected = selected
            self.numbered = numbered
        }
    }

    /// What marks the selected option: Claude Code's `❯` and Codex's `›`.
    static let pointers: Set<Unicode.Scalar> = ["\u{276F}", "\u{203A}"]

    let lines: [Line]
    private let raw: String

    init(_ raw: String) {
        self.raw = raw
        lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { Self.normalise(String($0)) }
    }

    private init(lines: [Line]) {
        self.lines = lines
        raw = ""
    }

    /// The dialog `pattern` describes, when it is the last thing on the pane: its lines
    /// from the title (the last line equal to the first marker) to the last line that is
    /// not blank, at most `maxDialogLines` of them, holding every other marker. Text
    /// further up, which a session's agent can print at will, is never part of it.
    func dialog(_ pattern: DialogPattern) -> PaneScreen? {
        guard let title = pattern.markers.first, let end = lines.lastIndex(where: { !$0.text.isEmpty }),
              let top = lines[...end].lastIndex(where: { $0.text == title })
        else { return nil }
        let block = lines[top...end]
        guard block.count <= DialogTable.maxDialogLines,
              pattern.markers.dropFirst().allSatisfy({ marker in block.contains { $0.text == marker } })
        else { return nil }
        return PaneScreen(lines: Array(block))
    }

    func matches(_ pattern: DialogPattern) -> Bool {
        dialog(pattern) != nil
    }

    /// The selected option's text when exactly one line is selected.
    var selection: String? {
        let selected = lines.filter(\.selected)
        return selected.count == 1 ? selected[0].text : nil
    }

    /// The options listed together with the selected one: the unbroken run of lines around
    /// it. Empty unless exactly one line is selected. An option is only ever chosen from
    /// this list, so the same words printed elsewhere on the pane are not an option.
    var options: [String] {
        guard selection != nil, let at = lines.firstIndex(where: \.selected) else { return [] }
        let above = lines[..<at].reversed().prefix { !$0.text.isEmpty }.reversed()
        let below = lines[at...].prefix { !$0.text.isEmpty }
        return (above + below).map(\.text)
    }

    var looksBusy: Bool {
        DialogTable.busyMarkers.contains { raw.contains($0) }
    }

    /// Claude is in the middle of a turn (not at its prompt).
    var looksWorking: Bool {
        raw.contains(DialogTable.workingMarker)
    }

    /// Trims whitespace and box drawing at both ends, then a leading pointer (selected) and
    /// an option number such as `2. `.
    static func normalise(_ line: String) -> Line {
        var text = trimmed(Substring(line))
        var selected = false
        if let first = text.unicodeScalars.first, pointers.contains(first) {
            selected = true
            text = trimmed(text.dropFirst())
        }
        let plain = dropOptionNumber(text)
        return Line(text: String(plain), selected: selected, numbered: plain.count != text.count)
    }

    private static func trimmed(_ text: Substring) -> Substring {
        guard let start = text.firstIndex(where: { !isPadding($0) }),
              let end = text.lastIndex(where: { !isPadding($0) })
        else { return "" }
        return text[start...end]
    }

    /// Whitespace or box drawing (U+2500–U+257F), the dialog borders.
    private static func isPadding(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { $0.properties.isWhitespace || (0x2500...0x257F).contains($0.value) }
    }

    private static func dropOptionNumber(_ text: Substring) -> Substring {
        let digits = text.prefix(while: \.isASCIIDigit)
        let rest = text.dropFirst(digits.count)
        guard !digits.isEmpty, rest.hasPrefix(". ") else { return text }
        return rest.dropFirst(2)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
