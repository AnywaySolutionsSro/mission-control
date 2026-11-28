import MCProtocol

/// Maps a `FileChange` item to one `Edit` tool call per path, id `<item id>#<path>`, in
/// path order. Lines added and removed come from the content (add, delete) or the
/// `unified_diff` (update).
enum CodexFileChangeMapper {
    /// More paths than this in one item are dropped: no single patch fills the timeline.
    static let maxPaths = 256

    static func items(for item: CodexItem, context: CodexItemContext) -> [TimelineItem] {
        let changes = (item.changes ?? [:]).sorted { $0.key < $1.key }.prefix(maxPaths)
        let status = CodexItemMapper.status(item.status)
        return changes.map { path, change in
            let id = CodexText.identifier(context.id + "#" + path)
            return TimelineItem(id: id, at: context.at, kind: .toolCall(call(path, change, id: id, status: status, context: context)))
        }
    }

    private static func call(
        _ path: String,
        _ change: CodexFileChange,
        id: String,
        status: ToolCall.Status,
        context: CodexItemContext
    ) -> ToolCall {
        let stats = stats(change)
        let target = change.movePath.map { path + " → " + $0 } ?? path
        return ToolCall(
            toolUseId: id,
            name: "Edit",
            summary: CodexText.line(target),
            detail: CodexText.optionalBlock(change.unifiedDiff ?? change.content, maxBytes: CodexText.detailBytes),
            status: status,
            durationMs: context.elapsedMs,
            filePath: CodexText.line(path, maxLength: CodexText.pathLength),
            linesAdded: stats?.added,
            linesRemoved: stats?.removed
        )
    }

    private static func stats(_ change: CodexFileChange) -> CodexDiffStats? {
        switch change.type {
        case "add": return CodexDiffStats(added: lineCount(change.content))
        case "delete": return CodexDiffStats(removed: lineCount(change.content))
        case "update": return CodexDiffStats(diff: change.unifiedDiff ?? "")
        default: return nil
        }
    }

    /// Lines in `text`; a last line without a newline counts too.
    static func lineCount(_ text: String?) -> Int {
        guard let utf8 = text?.utf8, let last = utf8.last else { return 0 }
        let newlines = utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        return last == UInt8(ascii: "\n") ? newlines : newlines + 1
    }
}
