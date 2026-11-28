import Foundation

/// Classifies `user` records that are not tool results: what the person typed, the
/// interrupt marker, or something Claude Code injected (hidden).
enum ClaudeUserPrompt {
    static let interruptMarkers: Set<String> = [
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
    ]

    private static let maxMarkerBytes = 128
    private static let humanSources: Set<String> = ["typed", "queued", "suggestion_accepted"]
    /// Text Claude Code wraps around slash commands, `!` bash mode, background-task
    /// notices and injected context.
    private static let injectedPrefixes = [
        "<command-name>", "<command-message>", "<command-args>", "<local-command-",
        "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<task-notification>",
        "<system-reminder>", "<user-prompt-submit-hook>",
    ]

    /// False for meta records, compaction summaries and prompts that did not come from
    /// the person (`promptSource` system, `origin.kind` other than human).
    static func isFromPerson(_ record: ClaudeJSON.Object) -> Bool {
        if ClaudeJSON.isTrue(record["isMeta"]) || ClaudeJSON.isTrue(record["isCompactSummary"]) {
            return false
        }
        if let source = record["promptSource"], !humanSources.contains(source as? String ?? "") {
            return false
        }
        if let origin = record["origin"] as? ClaudeJSON.Object, let kind = origin["kind"], kind as? String != "human" {
            return false
        }
        return true
    }

    /// The prompt's text: a plain string, or its text blocks joined; `[image]` when it
    /// holds only images. `nil` when there is nothing to show.
    static func text(of content: Any?) -> String? {
        let blocks = ClaudeJSON.blocks(content).compactMap { $0 as? ClaudeJSON.Object }
        let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        if !texts.isEmpty { return texts.joined(separator: "\n") }
        return blocks.contains { $0["type"] as? String == "image" } ? ClaudeToolResult.imagePlaceholder : nil
    }

    static func isInterrupt(_ text: String) -> Bool {
        text.utf8.count <= maxMarkerBytes
            && interruptMarkers.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func isInjected(_ text: String) -> Bool {
        let head = text.drop { $0.isWhitespace }
        return injectedPrefixes.contains { head.hasPrefix($0) }
    }
}
