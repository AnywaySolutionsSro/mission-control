import Foundation
import MCProtocol

/// What a conversation costs the client in memory, as an estimate that depends only on
/// what is held (spec §8a.2: at most `FeelBudget.clientBytesPerSession` per session).
///
/// It counts the UTF-8 bytes of every string held, twice where the store also keeps a
/// sanitized copy for drawing (a user message, a tool call), plus a fixed overhead per row
/// and per call for the records, the index entries and the cached row. It is an upper
/// estimate for the store; rendered Markdown is bounded separately by `MarkdownCache`.
enum TimelineMemory {
    /// Per row: its record, its place in the index, its cached row.
    static let rowOverhead = 256
    /// Per tool call: the same, with the call's fixed fields.
    static let callOverhead = 512

    /// The store's estimate for everything it holds.
    @MainActor static func bytes(of store: TimelineStore) -> Int {
        store.footprint
    }

    /// A message or a notice. The store keeps a user message's sanitized copy as well; an
    /// assistant's row shares the source.
    static func messageBytes(_ text: String, isUser: Bool) -> Int {
        rowOverhead + text.utf8.count * (isUser ? 2 : 1)
    }

    /// A tool call: its strings as received and as sanitized for drawing.
    static func callBytes(_ call: ToolCall) -> Int {
        let strings = [call.toolUseId, call.name, call.summary, call.detail, call.filePath, call.parentToolUseId]
        let text = strings.reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        return callOverhead + 2 * (text + questionBytes(call.question))
    }

    private static func questionBytes(_ prompt: QuestionPrompt?) -> Int {
        guard let prompt, let data = try? JSONEncoder().encode(prompt) else { return 0 }
        return data.count
    }
}
