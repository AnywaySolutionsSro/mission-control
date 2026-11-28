import Foundation
import MCProtocol

/// Turns the lines of a Codex CLI rollout file (`~/.codex/sessions/Y/M/D/rollout-….jsonl`)
/// into timeline items. Pure: it never touches the file system.
///
/// Codex 0.172 writes typed `event_msg/item_completed` records, only once an item is done,
/// so every tool call arrives finished. Older `legacy` sessions write only
/// `event_msg/user_message` and `event_msg/agent_message`; those are read when the
/// session header says so and no typed item has been seen. Everything in a rollout is
/// model or user written, so every string is cleaned and bounded on the way out.
public struct CodexRolloutParser: TimelineParser {
    /// Lines that can matter contain one of these; all others skip decoding entirely.
    private static let markers = ["\"item_completed\"", "\"user_message\"", "\"agent_message\"", "\"session_meta\""]
    private static let maxTimestampLength = 64

    private let maxLineBytes: Int
    private var lineNumber = 0
    private var legacyHistory = false
    private var sawTypedItem = false
    private var lastDate = Date(timeIntervalSince1970: 0)

    /// - Parameter maxLineBytes: longer lines are skipped without being decoded.
    public init(maxLineBytes: Int = 4 << 20) {
        self.maxLineBytes = maxLineBytes
    }

    public mutating func consume(line: Substring) -> [TimelineItem] {
        lineNumber += 1
        guard line.utf8.count <= maxLineBytes, Self.markers.contains(where: { line.contains($0) }),
              let record = try? JSONDecoder().decode(CodexLine.self, from: Data(line.utf8)),
              let payload = record.payload
        else { return [] }
        lastDate = date(of: record)
        switch (record.type, payload.type) {
        case ("session_meta", _):
            legacyHistory = (payload.historyMode ?? "legacy") == "legacy"
            return []
        case ("event_msg", "item_completed"):
            sawTypedItem = true
            guard let item = payload.item else { return [] }
            return CodexItemMapper.items(for: item, context: context(item, payload))
        case ("event_msg", "user_message"):
            return legacy(payload.message, maxBytes: CodexText.userBytes) { .userMessage(text: $0) }
        case ("event_msg", "agent_message"):
            return legacy(payload.message, maxBytes: CodexText.assistantBytes) { .assistantText(text: $0) }
        default:
            return []
        }
    }

    private func context(_ item: CodexItem, _ payload: CodexPayload) -> CodexItemContext {
        let fallback = "\(payload.turnId ?? "codex")#\(lineNumber)"
        return CodexItemContext(
            id: CodexText.identifier(item.id ?? fallback),
            at: lastDate,
            elapsedMs: CodexTime.elapsed(from: payload.startedAtMs, to: payload.completedAtMs)
        )
    }

    private func legacy(
        _ message: String?,
        maxBytes: Int,
        kind: (String) -> TimelineItem.Kind
    ) -> [TimelineItem] {
        guard legacyHistory, !sawTypedItem, let message else { return [] }
        let context = CodexItemContext(id: "codex-line-\(lineNumber)", at: lastDate, elapsedMs: nil)
        return CodexItemMapper.message(message, context: context, maxBytes: maxBytes, kind: kind)
    }

    /// The record's timestamp, else its completion time, else the last date seen.
    private func date(of record: CodexLine) -> Date {
        if let stamp = record.timestamp, stamp.utf8.count <= Self.maxTimestampLength,
           let date = Self.parse(stamp) {
            return date
        }
        if let completed = record.payload?.completedAtMs, completed.isFinite {
            return Date(timeIntervalSince1970: completed / 1000)
        }
        return lastDate
    }

    private static func parse(_ stamp: String) -> Date? {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return (try? fractional.parse(stamp)) ?? (try? Date.ISO8601FormatStyle().parse(stamp))
    }
}
