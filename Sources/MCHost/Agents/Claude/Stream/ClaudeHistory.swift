import Foundation
import MCProtocol

/// A Claude conversation's earlier messages, for one the host did not just drive (spec §4.5,
/// ruling R4). `claude -p --resume` replays nothing and the protocol has no history call, so
/// the transcript the CLI wrote is read once, by the parser that has always read it.
///
/// - **Confined.** The file is `<projects>/<project>/<conversation id>.jsonl`, the id must be
///   a UUID, and `TranscriptTailer` refuses a symlink, a file that is not regular or not the
///   user's, and anything whose real path is outside the projects folder.
/// - **Bounded.** At most `limitBytes` are read, from the end of a longer file, and at most
///   `maxItems` of the newest items are returned.
/// - **Once.** Nothing is watched or polled afterwards: the live stream continues the list.
///
/// Every item's text is sanitized and bounded by `ClaudeTranscriptParser`.
enum ClaudeHistory {
    static let maxItems = 4_096
    static let defaultLimitBytes = 16 << 20
    /// Where the CLI keeps its files when the user moved them.
    static let configDirectoryVariable = "CLAUDE_CONFIG_DIR"
    static let homeVariable = "HOME"
    static let projectsFolder = "projects"

    /// The items of conversation `conversationId`, started in `cwd`, oldest first: each id
    /// once, in the place it first had, with what it last was. Empty when there is no such
    /// transcript or it may not be read.
    static func read(conversationId: String, cwd: String, home: String, limitBytes: Int = defaultLimitBytes) -> [TimelineItem] {
        read(conversationId: conversationId, cwd: cwd, projects: ClaudeTranscriptPath.allowedRoot(home: home), limitBytes: limitBytes)
    }

    /// The same, from a projects folder that may not be under the home's `.claude`.
    /// `betweenLooks` runs after the file was measured and before it is read (for tests).
    static func read(
        conversationId: String, cwd: String, projects: URL, limitBytes: Int = defaultLimitBytes, betweenLooks: () -> Void = {}
    ) -> [TimelineItem] {
        // The project's folder name does not depend on the home: only the root is replaced.
        guard let resolved = ClaudeTranscriptPath.resolve(cwd: cwd, sessionId: conversationId, home: "/") else { return [] }
        let project = resolved.deletingLastPathComponent().lastPathComponent
        let path = projects.appendingPathComponent(project).appendingPathComponent(resolved.lastPathComponent).path
        guard ClaudeTranscriptPath.validate(path, root: projects) != nil else { return [] }
        var tailer = TranscriptTailer(path: path, allowedRoot: projects.path, readBudget: max(0, limitBytes))
        guard case .read = tailer.skipToTail(keeping: max(0, limitBytes)) else { return [] }
        betweenLooks()
        var parser = ClaudeTranscriptParser()
        var collected = Collected()
        var texts = StreamTextIds()
        // A `reset` (the file was replaced between the two looks at it) comes before any line
        // of this one read, so there is nothing to take back.
        _ = tailer.poll { event in
            guard case .line(let line) = event else { return }
            let message = assistantMessageId(line)
            for item in parser.consume(line: line) { collected.add(texts.named(item, message: message)) }
        }
        return Array(collected.items.suffix(maxItems))
    }

    /// The projects folder of a session with this environment: under `CLAUDE_CONFIG_DIR` when
    /// the user set one, else under the home's `.claude`. Nil when neither names an absolute
    /// path: then no transcript is read.
    static func projects(environment: [String: String]) -> URL? {
        if let moved = environment[configDirectoryVariable], moved.hasPrefix("/") {
            return URL(fileURLWithPath: moved).appendingPathComponent(projectsFolder)
        }
        guard let home = environment[homeVariable], home.hasPrefix("/") else { return nil }
        return ClaudeTranscriptPath.allowedRoot(home: home)
    }

    static let forkNoticeId = "notice:claude:history"
    static let forkNoticeText = "The conversation before this fork is too long to show here."

    /// `items` up to and including the item called `id`: what a fork at that item starts
    /// with. When no item is called that (the fork's point is older than what was read),
    /// nothing after it can be told from what came before: one notice says so, and no
    /// message of the source is shown. With no `id` the fork starts with all of it.
    static func cut(_ items: [TimelineItem], after id: String?, at now: Date) -> [TimelineItem] {
        guard let id else { return items }
        guard let index = items.lastIndex(where: { $0.id == id }) else {
            return [TimelineItem(id: forkNoticeId, at: now, kind: .notice(text: forkNoticeText))]
        }
        return Array(items[...index])
    }

    /// The `message.id` of an `assistant` record (`msg_…`), bounded; nil for any other line.
    static func assistantMessageId(_ line: Substring) -> String? {
        guard line.contains(#""assistant""#),
              let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              record["type"] as? String == "assistant",
              let message = record["message"] as? [String: Any], let id = message["id"] as? String,
              (1...StreamTextIds.maxIdBytes).contains(id.utf8.count), !id.contains(":")
        else { return nil }
        return id
    }

    /// Names an assistant text item as the live stream names it (`<message id>:t<n>`, the
    /// n-th text block of that message, as `ClaudeEventMapper` counts them), so a restored
    /// session's replay and its history name the same text the same way. A record without
    /// a message id keeps the transcript's own id.
    struct StreamTextIds {
        static let maxIdBytes = 128
        /// The most messages counted; past it, text keeps the transcript's id.
        static let maxMessages = 8_192
        private var counts: [String: Int] = [:]

        mutating func named(_ item: TimelineItem, message: String?) -> TimelineItem {
            guard case .assistantText = item.kind, let message else { return item }
            guard let place = counts[message] ?? (counts.count < Self.maxMessages ? 0 : nil) else { return item }
            counts[message] = place + 1
            return TimelineItem(id: "\(message):t\(place)", at: item.at, kind: item.kind)
        }
    }

    /// Items by id: a later item with a known id replaces the earlier one where it stands.
    private struct Collected {
        private(set) var items: [TimelineItem] = []
        private var places: [String: Int] = [:]

        mutating func add(_ item: TimelineItem) {
            if let place = places[item.id] {
                items[place] = item
            } else {
                places[item.id] = items.count
                items.append(item)
            }
        }
    }
}
