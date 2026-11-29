import Foundation
import MCProtocol

/// The conversation of a session whose agent is not running, read from what the agent
/// left on disk (spec §4.5): shown before the session is used again, and after a restart.
///
/// - Claude: its transcript, through `ClaudeHistory`.
/// - Codex: the thread's rollout under `~/.codex/sessions`, found by the thread id in its
///   file name, through the rollout parser. A running Codex session reads its history from
///   the app-server instead (`AgentSession.history`).
///
/// Read once and bounded; nothing is watched. Every path is confined to the agent's own
/// folder under `home` and checked by the reader (`TranscriptTailer`): a link, a file that
/// is not the user's, or one outside that folder is not read. Anything that cannot be read
/// is an empty conversation.
enum ColdHistory {
    /// The most of a rollout that is read, from its end, and the most items returned.
    static let limitBytes = 16 << 20
    static let maxItems = 4_096
    /// Day folders looked into, newest first, and entries read per folder.
    static let maxFolders = 512
    static let maxEntries = 2_048

    static func read(agent: AgentKind, conversationId: String, cwd: String, home: String) -> [TimelineItem] {
        switch agent {
        case .claude: ClaudeHistory.read(conversationId: conversationId, cwd: cwd, home: home)
        case .codex: codex(threadId: conversationId, root: CodexRolloutPath.allowedRoot(home: home))
        case .unknown: []
        }
    }

    /// The rollout of `threadId` under `root`, oldest item first, each id once.
    static func codex(threadId: String, root: URL) -> [TimelineItem] {
        guard let path = rollout(of: threadId, root: root) else { return [] }
        var tailer = TranscriptTailer(path: path.path, allowedRoot: root.path, readBudget: limitBytes)
        guard case .read = tailer.skipToTail(keeping: limitBytes) else { return [] }
        var parser = CodexRolloutParser()
        var order: [String] = []
        var items: [String: TimelineItem] = [:]
        _ = tailer.poll { event in
            // A `reset` (the file was replaced between the two looks at it) comes before any
            // line of this read, so there is nothing to take back.
            if case .line(let line) = event {
                for item in parser.consume(line: line) where items.updateValue(item, forKey: item.id) == nil {
                    order.append(item.id)
                }
            }
        }
        return order.suffix(maxItems).compactMap { items[$0] }
    }

    /// The newest `rollout-…-<thread id>.jsonl` under `root/<yyyy>/<mm>/<dd>`, if it passes
    /// `CodexRolloutPath.validate`. The id must be a UUID, so it names no path.
    static func rollout(of threadId: String, root: URL, maxFolders: Int = ColdHistory.maxFolders) -> URL? {
        guard UUID(uuidString: threadId) != nil else { return nil }
        let suffix = "-" + threadId.lowercased() + CodexRolloutPath.fileSuffix
        var looked = 0
        for year in numbered(root.path) {
            for month in numbered(year) {
                for day in numbered(month) {
                    looked += 1
                    guard looked <= maxFolders else { return nil }
                    let match = entries(of: day).filter { $0.hasPrefix(CodexRolloutPath.filePrefix) && $0.lowercased().hasSuffix(suffix) }
                        .max()
                    if let match { return CodexRolloutPath.validate(day + "/" + match, root: root) }
                }
            }
        }
        return nil
    }

    /// Sub-folders named only by digits, highest first.
    private static func numbered(_ directory: String) -> [String] {
        entries(of: directory).filter { (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }
            .sorted(by: >).map { directory + "/" + $0 }
    }

    private static func entries(of directory: String) -> [String] {
        Array(((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).prefix(maxEntries))
    }
}
