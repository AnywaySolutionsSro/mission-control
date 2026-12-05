import Foundation
import MCProtocol

/// A terminal session of the app's tmux server that runs an agent's TUI and that is not a
/// window Octopod opened: one a build from before structured sessions (migration 18)
/// started, whose session the store no longer has. Its identity is the tmux session's id
/// (and name), its pane's pid and that process's start time: an End kills it only while
/// they still hold.
struct LingeringTerminal: Equatable, Sendable {
    let name: String
    /// tmux's id of the session, `$<n>`.
    let sessionId: String
    let agent: AgentKind
    /// The conversation its command line names (`--resume`, `--session-id`, `resume`), a
    /// lowercase UUID; nil when it names none or cannot be read. Even when it names one, the
    /// TUI may have moved to another since (`/clear`, `/resume`): see `holds`.
    let conversationId: String?
    /// The folder it runs in, symlinks resolved: Codex's `--cd`, else the pane's folder. Nil
    /// when neither is readable.
    let folder: String?
    let pid: Int32
    let startedAt: Date

    var id: String { LingeringTerminals.terminalPrefix + name }

    var wire: LingeringSession {
        LingeringSession(id: id, kind: .terminal, agent: agent, name: name, conversationId: conversationId, cwd: folder)
    }

    var identity: ProcessIdentity { ProcessIdentity(pid: pid, pgid: pid, startedAt: startedAt) }

    /// Whether this TUI may run conversation `conversation` of `agent` in `folder`: it names
    /// that conversation, or it is that agent and runs in that folder (a TUI can switch to
    /// any conversation of its folder), or one of the two folders is not known. Fails closed.
    func holds(agent: AgentKind, conversation: String, folder: String?) -> Bool {
        if conversationId == conversation.lowercased() { return true }
        guard agent == self.agent else { return false }
        guard let mine = self.folder, let folder else { return true }
        return mine == LingeringTerminals.canonical(folder)
    }
}

/// Finding lingering terminals in tmux's pane listing. tmux and the process table are read
/// by the caller.
enum LingeringTerminals {
    static let terminalPrefix = "terminal:"
    static let agentPrefix = "agent:"
    /// The longest tmux session name taken: longer ones are no window Octopod's builds named.
    static let maxNameBytes = 64
    /// A command line with more tokens than this is not read past them.
    static let maxTokens = 512

    /// What one pane runs, as far as it can be read.
    struct Reading: Equatable {
        let agent: AgentKind
        let conversation: String?
        let folder: String?
    }

    /// Each tmux session whose first live pane runs `claude` or `codex` (`reading`) and
    /// whose process the kernel can name, except the sessions named in `excluding` (the
    /// windows of sessions in a terminal, and the sign-in windows). One per tmux session.
    static func find(
        in panes: [TmuxPane], excluding: Set<String>, probe: OrphanReaper.Probe
    ) -> [LingeringTerminal] {
        var seen: Set<String> = []
        var found: [LingeringTerminal] = []
        for pane in panes where !pane.dead && !excluding.contains(pane.session) && !seen.contains(pane.session) {
            guard pane.session.utf8.count <= maxNameBytes, let reading = reading(pane, executable: probe.executable),
                  let started = probe.startTime(pane.pid)
            else { continue }
            seen.insert(pane.session)
            let folder = reading.folder ?? (pane.path.hasPrefix("/") ? pane.path : nil)
            found.append(LingeringTerminal(
                name: pane.session, sessionId: pane.sessionId, agent: reading.agent, conversationId: reading.conversation,
                folder: folder.map(canonical), pid: pane.pid, startedAt: started))
        }
        return found
    }

    /// The agent a pane runs: from its start command when it reads (`agentCommand`); else
    /// any word of it whose file name is `claude` or `codex` (a path with a space, odd
    /// arguments); else the program the kernel names for its process. The last two read no
    /// conversation and no folder: the TUI is then taken to hold more, never less.
    static func reading(_ pane: TmuxPane, executable: (Int32) -> String?) -> Reading? {
        if let strict = agentCommand(pane.command) { return strict }
        let named = tokens(pane.command).lazy.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
            .compactMap(agent(named:)).first
        guard let agent = named ?? executable(pane.pid).flatMap(agent(named:)) else { return nil }
        return Reading(agent: agent, conversation: nil, folder: nil)
    }

    /// The agent a program path names by its file name.
    static func agent(named path: String) -> AgentKind? {
        switch fileName(path) {
        case "claude": .claude
        case "codex": .codex
        default: nil
        }
    }

    /// The agent a pane's command runs, the conversation and (Codex) the folder it names.
    /// `/usr/bin/env` with its `-u NAME` and `NAME=value` in front (what `TmuxController`
    /// puts there) is passed over; the program is the next word, by its file name.
    static func agentCommand(_ command: String) -> Reading? {
        var words = ArraySlice(tokens(command))
        if let first = words.first, fileName(first) == "env" {
            words = words.dropFirst()
            while let word = words.first, word.hasPrefix("-") || isAssignment(word) {
                words = words.dropFirst(word == "-u" ? 2 : 1)
            }
        }
        guard let program = words.first, let agent = agent(named: program) else { return nil }
        let arguments = Array(words.dropFirst())
        if agent == .claude { return Reading(agent: .claude, conversation: claudeConversation(arguments), folder: nil) }
        return Reading(agent: .codex, conversation: codexConversation(arguments), folder: codexFolder(arguments))
    }

    /// The first `--resume <id>`, `-r <id>`, `--session-id <id>` or `=` form that holds a
    /// conversation id, before `--`.
    static func claudeConversation(_ arguments: [String]) -> String? {
        let options: Set<String> = ["--resume", "-r", "--session-id"]
        for (index, word) in arguments.enumerated() {
            guard word != "--" else { return nil }
            var value: String?
            if options.contains(word), arguments.indices.contains(index + 1) { value = arguments[index + 1] }
            for option in ["--resume=", "--session-id="] where word.hasPrefix(option) { value = String(word.dropFirst(option.count)) }
            if let id = value.flatMap(conversationId) { return id }
        }
        return nil
    }

    /// `resume <id>` or `resume -- <id>` as the first words.
    static func codexConversation(_ arguments: [String]) -> String? {
        guard arguments.first == "resume" else { return nil }
        let rest = arguments.dropFirst().drop { $0 == "--" }
        return rest.first.flatMap(conversationId)
    }

    /// Codex's `--cd <path>`, `-C <path>` or `--cd=<path>`, before `--`: an absolute path.
    static func codexFolder(_ arguments: [String]) -> String? {
        for (index, word) in arguments.enumerated() {
            guard word != "--" else { return nil }
            var value: String?
            if word == "--cd" || word == "-C", arguments.indices.contains(index + 1) { value = arguments[index + 1] }
            if word.hasPrefix("--cd=") { value = String(word.dropFirst("--cd=".count)) }
            if let value, value.hasPrefix("/") { return value }
        }
        return nil
    }

    /// A conversation id as both agents write them, lowercase; nil for anything else.
    static func conversationId(_ word: String) -> String? {
        guard HostEngine.isConversationId(word) else { return nil }
        return word.lowercased()
    }

    /// A folder as compared: standardized, symlinks resolved (`/tmp` is `/private/tmp`).
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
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
