import MCProtocol

/// Reads a `tool_result` block and its record's `toolUseResult`: the bounded preview shown
/// as the call's detail, and the lines an edit added and removed.
enum ClaudeToolResult {
    static let maxDetailBytes = 4 << 10
    static let imagePlaceholder = "[image]"

    private static let editTools: Set<String> = ["Edit", "Write", "MultiEdit"]
    private static let persistedOpen = "<persisted-output>"
    private static let persistedClose = "</persisted-output>"
    private static let errorOpen = "<tool_use_error>"
    private static let errorClose = "</tool_use_error>"
    private static let previewHeader = "\nPreview"

    /// The result's text, sanitized and cut to 4 KiB; `nil` when there is none.
    static func detail(_ content: Any?) -> String? {
        guard let raw = text(of: content) else { return nil }
        let shown = TextSanitizer.multiline(unwrap(raw), maxBytes: maxDetailBytes)
        return shown.isEmpty ? nil : shown
    }

    /// Lines added and removed by Edit, Write and MultiEdit: counted from the
    /// `structuredPatch` hunks, or for a newly created file, its line count.
    static func lineCounts(toolName: String, toolUseResult: Any?) -> (added: Int, removed: Int)? {
        guard editTools.contains(toolName), let result = toolUseResult as? ClaudeJSON.Object else { return nil }
        if let hunks = result["structuredPatch"] as? [Any], !hunks.isEmpty {
            return patchCounts(hunks)
        }
        if result["type"] as? String == "create", let content = result["content"] as? String {
            return (lineCount(content), 0)
        }
        return nil
    }

    private static func text(of content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let blocks = content as? [Any] else { return nil }
        let parts = blocks.prefix(ClaudeJSON.maxBlocks).compactMap { value -> String? in
            guard let block = value as? ClaudeJSON.Object else { return nil }
            switch block["type"] as? String {
            case "text": return block["text"] as? String
            case "image": return imagePlaceholder
            default: return nil
            }
        }
        return parts.joined(separator: "\n")
    }

    /// Drops the `<persisted-output>` and `<tool_use_error>` wrappers Claude Code puts
    /// around oversized and failed results.
    private static func unwrap(_ text: String) -> String {
        if let preview = persistedPreview(text) { return preview }
        guard text.hasPrefix(errorOpen) else { return text }
        return text.replacingOccurrences(of: errorOpen, with: "").replacingOccurrences(of: errorClose, with: "")
    }

    /// The preview Claude Code kept of an oversized output (after its `Preview…:` line),
    /// or the wrapper's whole contents when there is no such line.
    private static func persistedPreview(_ text: String) -> String? {
        guard let open = text.range(of: persistedOpen) else { return nil }
        let after = text[open.upperBound...]
        let inner = after.range(of: persistedClose).map { after[..<$0.lowerBound] } ?? after
        guard let header = inner.range(of: previewHeader),
              let newline = inner[header.upperBound...].firstIndex(of: "\n")
        else { return String(inner) }
        return String(inner[inner.index(after: newline)...])
    }

    private static func patchCounts(_ hunks: [Any]) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for case let hunk as ClaudeJSON.Object in hunks {
            for case let line as String in hunk["lines"] as? [Any] ?? [] {
                switch line.utf8.first {
                case UInt8(ascii: "+"): added += 1
                case UInt8(ascii: "-"): removed += 1
                default: continue
                }
            }
        }
        return (added, removed)
    }

    /// Lines in a file's text; a final line without a newline counts.
    private static func lineCount(_ content: String) -> Int {
        let newlines = content.utf8.reduce(0) { $0 + ($1 == UInt8(ascii: "\n") ? 1 : 0) }
        let unterminated = content.utf8.last.map { $0 != UInt8(ascii: "\n") } ?? false
        return newlines + (unterminated ? 1 : 0)
    }
}
