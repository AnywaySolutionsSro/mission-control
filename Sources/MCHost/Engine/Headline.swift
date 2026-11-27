import Foundation
import MCProtocol

/// The one-line summary of a permission request shown on cards and sent to ntfy, and the
/// capped detail shown on the card. The headline is the only tool text that leaves the host.
public enum Headline {
    public static let maxLength = 120
    /// Detail is raw (the UI reveals hidden characters) but capped so events stay small.
    public static let maxDetailLength = 8_192
    /// Summaries are cut before sanitising so a huge input costs little.
    private static let maxSummaryScan = 1_024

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

    /// The Bash command, or the tool input as compact JSON, capped at `maxDetailLength`.
    public static func detail(toolName: String, input: JSONValue) -> String {
        let text: String
        if toolName == "Bash", let command = input["command"]?.stringValue {
            text = command
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            text = (try? encoder.encode(input)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        guard text.count > maxDetailLength else { return text }
        return String(text.prefix(maxDetailLength - 1)) + "…"
    }
}
