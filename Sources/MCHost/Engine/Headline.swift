import Foundation
import MCProtocol

/// The one-line summary of a permission request shown on cards, the phone push text, and
/// the capped detail shown on the card.
public enum Headline {
    public static let maxLength = 120
    /// Detail is raw (the UI reveals hidden characters) but capped so events stay small.
    public static let maxDetailBytes = 4_096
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
    public static func make(toolName: String, input: JSONValue, project: String) -> String {
        var text = project + " · " + toolName
        if let field = summaryFields[toolName], let summary = input[field]?.stringValue {
            text += ": " + String(summary.prefix(maxSummaryScan))
        }
        return TextSanitizer.plain(text, maxLength: maxLength)
    }

    /// The ntfy push: "<project> · <tool> needs you". Never any tool input.
    public static func notification(toolName: String, project: String) -> String {
        TextSanitizer.plain(project + " · " + toolName + " needs you", maxLength: maxLength)
    }

    /// The Bash command, or the tool input as compact JSON, capped at `maxDetailBytes`.
    public static func detail(toolName: String, input: JSONValue) -> String {
        let text: String
        if toolName == "Bash", let command = input["command"]?.stringValue {
            text = command
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            text = (try? encoder.encode(input)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        return truncate(text, maxBytes: maxDetailBytes)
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
