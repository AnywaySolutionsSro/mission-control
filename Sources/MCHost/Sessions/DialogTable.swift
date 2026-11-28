import Foundation

/// What the host does on a recognised dialog.
public enum DialogAction: Sendable, Equatable {
    /// Moves the selection down until `option` is the one selected line, then presses Enter.
    /// Enter is never pressed while anything else is selected.
    case choose(String)
    /// Presses these keys.
    case press([TmuxKey])
}

/// One known full-screen prompt of the Claude Code TUI that hooks do not cover.
public struct DialogPattern: Sendable, Equatable {
    public let id: String
    /// Every marker must equal a whole line of the screen, once borders, the selection
    /// pointer and option numbers are stripped (`PaneScreen`). Exact text, never a substring.
    public let markers: [String]
    public let action: DialogAction
}

/// The dialogs the host answers without the user, for the Claude Code version they were
/// read from. A screen that matches none of them gets no keys.
public enum DialogTable {
    /// The Claude Code release these texts and key paths were taken from.
    public static let version = "claude-code 2.1.332"

    public static let patterns: [DialogPattern] = [
        // First run in a folder. "No, exit" is listed first and focused.
        DialogPattern(
            id: "trust-folder",
            markers: ["Accessing workspace:", "Yes, I trust this folder"],
            action: .choose("Yes, I trust this folder")
        ),
        // Launching in bypass mode, which the user picked. "No, exit" is listed first and focused.
        DialogPattern(
            id: "bypass-permissions",
            markers: ["WARNING: Claude Code running in Bypass Permissions mode", "Yes, I accept"],
            action: .choose("Yes, I accept")
        ),
        // Escape is the dialog's own "keep browser tools off".
        DialogPattern(
            id: "chrome-extension",
            markers: ["Claude in Chrome extension detected"],
            action: .press([.escape])
        ),
        // Resuming a long idle conversation: the user asked to resume it.
        DialogPattern(
            id: "resume-conversation",
            markers: ["Resume this conversation?", "Start a new conversation"],
            action: .choose("Resume")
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
    }

    static let pointer: Unicode.Scalar = "\u{276F}"

    let lines: [Line]
    private let raw: String

    init(_ raw: String) {
        self.raw = raw
        lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map { Self.normalise(String($0)) }
    }

    func matches(_ pattern: DialogPattern) -> Bool {
        pattern.markers.allSatisfy { marker in lines.contains { $0.text == marker } }
    }

    /// The selected option's text when exactly one line is selected.
    var selection: String? {
        let selected = lines.filter(\.selected)
        return selected.count == 1 ? selected[0].text : nil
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
        if text.unicodeScalars.first == pointer {
            selected = true
            text = trimmed(text.dropFirst())
        }
        return Line(text: String(dropOptionNumber(text)), selected: selected)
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
