import Foundation

/// Whether a Claude Code transcript's last turn has ended, read from its records (W4-LIVE
/// B3): after a host restart, a session whose `Stop` hook found no host is still `working`.
///
/// Claude Code 2.1.332 closes a turn with `system` records (`stop_hook_summary`, then
/// `turn_duration`) after the last assistant message; an interrupt writes the
/// `[Request interrupted by user]` prompt. A person's prompt, an assistant message or a tool
/// result opens or continues a turn. Everything else (snapshots, slash-command and injected
/// records, other system notes) says nothing either way.
struct ClaudeTurnEnd {
    /// The `system` subtypes written when a turn ends.
    static let endSubtypes: Set<String> = ["turn_duration", "stop_hook_summary"]
    /// Bytes read from the end of a transcript.
    static let defaultTailBytes = 1_048_576

    /// True: the last turn ended; false: one is under way; nil: nothing read told.
    private(set) var ended: Bool?

    mutating func consume(_ line: Substring) {
        guard let range = ClaudeRecordPeek.typeRange(in: line) else { return }
        let type = line[range]
        guard type == "system" || type == "assistant" || type == "user",
              let record = ClaudeJSON.object(from: line)
        else { return }
        switch type {
        case "system":
            if let subtype = record["subtype"] as? String, Self.endSubtypes.contains(subtype) { ended = true }
        case "assistant":
            ended = false
        default:
            user(record)
        }
    }

    private mutating func user(_ record: ClaudeJSON.Object) {
        let content = (record["message"] as? ClaudeJSON.Object)?["content"]
        let blocks = ClaudeJSON.blocks(content).compactMap { $0 as? ClaudeJSON.Object }
        if blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
            ended = false
            return
        }
        guard ClaudeUserPrompt.isFromPerson(record), let text = ClaudeUserPrompt.text(of: content),
              !ClaudeUserPrompt.isInjected(text)
        else { return }
        ended = ClaudeUserPrompt.isInterrupt(text)
    }

    /// The transcript at `path` (checked as `TranscriptTailer` checks it), its last
    /// `tailBytes` only. The tail's first line may be cut, so it is dropped.
    static func read(path: String, root: String, tailBytes: Int = defaultTailBytes) -> Bool? {
        var tailer = TranscriptTailer(path: path, allowedRoot: root)
        guard case .read = tailer.skipToTail(keeping: tailBytes) else { return nil }
        var state = ClaudeTurnEnd()
        var dropNext = tailer.offset > 0
        _ = tailer.poll { event in
            if case .line(let line) = event {
                if dropNext {
                    dropNext = false
                } else {
                    state.consume(line)
                }
            }
        }
        return state.ended
    }
}
