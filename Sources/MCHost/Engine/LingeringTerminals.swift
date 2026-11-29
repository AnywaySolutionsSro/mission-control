import Foundation
import MCProtocol

/// A terminal session of the app's tmux server that runs an agent's TUI and that is not a
/// window Octopod opened: one a build from before structured sessions (migration 18)
/// started, whose session the store no longer has. Its identity is the tmux session's name,
/// its pane's pid and that process's start time: an End kills it only while all three
/// still hold.
struct LingeringTerminal: Equatable, Sendable {
    let name: String
    let agent: AgentKind
    /// The conversation its command line names (`--resume`, `--session-id`, `resume`), a
    /// lowercase UUID; nil when it names none (a Codex TUI on a new thread).
    let conversationId: String?
    let cwd: String?
    let pid: Int32
    let startedAt: Date

    var id: String { LingeringTerminals.terminalPrefix + name }

    var wire: LingeringSession {
        LingeringSession(id: id, kind: .terminal, agent: agent, name: name, conversationId: conversationId, cwd: cwd)
    }

    var identity: ProcessIdentity { ProcessIdentity(pid: pid, pgid: pid, startedAt: startedAt) }
}

/// Finding lingering terminals in tmux's pane listing. Pure: tmux and the process table are
/// read by the caller.
enum LingeringTerminals {
    static let terminalPrefix = "terminal:"
    static let agentPrefix = "agent:"
    /// The longest tmux session name taken: longer ones are no window Octopod's builds named.
    static let maxNameBytes = 64
    /// A command line with more tokens than this is not read.
    static let maxTokens = 512

    /// Each tmux session whose first live pane runs `claude` or `codex` and whose process
    /// the kernel can name, except the sessions named in `excluding` (the stored sessions'
    /// windows and the sign-in windows). One per tmux session, in tmux's order.
    static func find(
        in panes: [TmuxPane], excluding: Set<String>, startTime: (Int32) -> Date?
    ) -> [LingeringTerminal] {
        var seen: Set<String> = []
        var found: [LingeringTerminal] = []
        for pane in panes where !pane.dead && !excluding.contains(pane.session) && !seen.contains(pane.session) {
            guard pane.session.utf8.count <= maxNameBytes, let (agent, conversation) = agentCommand(pane.command),
                  let started = startTime(pane.pid)
            else { continue }
            seen.insert(pane.session)
            let cwd = pane.path.hasPrefix("/") ? pane.path : nil
            found.append(LingeringTerminal(
                name: pane.session, agent: agent, conversationId: conversation, cwd: cwd, pid: pane.pid, startedAt: started))
        }
        return found
    }

    /// The agent a pane's command runs, and the conversation it names. `/usr/bin/env` with
    /// its `-u NAME` and `NAME=value` in front (what `TmuxController` puts there) is passed
    /// over; the program is the next word, by its file name. Nil when it is neither agent.
    static func agentCommand(_ command: String) -> (AgentKind, String?)? {
        var words = tokens(command)[...]
        if let first = words.first, fileName(first) == "env" {
            words = words.dropFirst()
            while let word = words.first, word.hasPrefix("-") || isAssignment(word) {
                words = words.dropFirst(word == "-u" ? 2 : 1)
            }
        }
        guard let program = words.first else { return nil }
        let arguments = Array(words.dropFirst())
        switch fileName(program) {
        case "claude": return (.claude, claudeConversation(arguments))
        case "codex": return (.codex, codexConversation(arguments))
        default: return nil
        }
    }

    /// `--resume <id>`, `-r <id>`, `--session-id <id>` or their `=` forms, before `--`.
    static func claudeConversation(_ arguments: [String]) -> String? {
        let options: Set<String> = ["--resume", "-r", "--session-id"]
        for (index, word) in arguments.enumerated() {
            guard word != "--" else { return nil }
            if options.contains(word), arguments.indices.contains(index + 1) { return conversationId(arguments[index + 1]) }
            for option in ["--resume=", "--session-id="] where word.hasPrefix(option) {
                return conversationId(String(word.dropFirst(option.count)))
            }
        }
        return nil
    }

    /// `resume <id>` or `resume -- <id>` as the first words.
    static func codexConversation(_ arguments: [String]) -> String? {
        guard arguments.first == "resume" else { return nil }
        let rest = arguments.dropFirst().drop { $0 == "--" }
        return rest.first.flatMap(conversationId)
    }

    /// A conversation id as both agents write them, lowercase; nil for anything else.
    static func conversationId(_ word: String) -> String? {
        guard HostEngine.isConversationId(word) else { return nil }
        return word.lowercased()
    }

    /// tmux prints a command as words, quoting one that needs it with `'…'` or `"…"`. Words
    /// are split at spaces and tabs, and one pair of quotes around a whole word is removed.
    static func tokens(_ command: String) -> [String] {
        command.split(whereSeparator: { $0 == " " || $0 == "\t" }).prefix(maxTokens).map { word in
            for quote in ["'", "\""] where word.count >= 2 && word.hasPrefix(quote) && word.hasSuffix(quote) {
                return String(word.dropFirst().dropLast())
            }
            return String(word)
        }
    }

    private static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "=") else { return false }
        return TmuxController.isValidEnvironmentKey(String(word[..<equals]))
    }
}
