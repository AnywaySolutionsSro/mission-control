import Foundation
import MCProtocol

/// One hook as a config file lists it. `command` is the config's own text, unredacted: the
/// host needs it to find the scripts it names. A tool shows it through `ConfigRedactor`.
struct HookEntry: Equatable, Sendable {
    let agent: AgentKind
    let event: String
    let matcher: String?
    let command: String
    /// Seconds as the config gives them, without a fraction; nil when it gives none.
    let timeout: Int?
    let source: ConfigTarget
    /// Its place in the agent's list, from 0: what `list_hooks` shows.
    let index: Int
}

/// The hooks of an agent, read from its config files, and the scripts the doctor may read
/// because a hook runs them (spec §15.2).
enum HookCatalog {
    static let maxHooks = 100
    static let maxEventBytes = 64
    static let maxMatcherBytes = 200
    /// A hook with a longer command is not listed.
    static let maxCommandBytes = 4 << 10
    static let maxScriptPaths = 16
    /// A script file larger than this is refused, not cut.
    static let maxScriptFileBytes = 256 << 10
    static let maxScriptLines = 400
    static let maxScriptBytes = 32 << 10

    /// Files read as lines of code or prose; anything else below a config folder is data.
    static let scriptExtensions: Set<String> = ["sh", "bash", "zsh", "fish", "js", "mjs", "cjs", "ts", "py", "rb", "pl", "php"]
    static let markdownExtensions: Set<String> = ["md", "markdown"]
    /// Never a hook script, whatever a hook names: the account file and the shells' own
    /// startup files, where people keep exported tokens.
    static let unreadableNames: Set<String> = [
        ".claude.json", ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login",
        ".bash_logout", ".profile", "config.fish",
    ]

    /// The lower-case extension of a path's file name; empty when it has none.
    static func fileExtension(_ path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    static let neverRead = ToolRefusal("refused: that file is never read")
    static let notAHookScript = ToolRefusal("refused: no hook runs that file")
    static let notFound = ToolRefusal("not found")
    static let notText = ToolRefusal("refused: not a regular text file")
    static let tooLarge = ToolRefusal("refused: the file is too large")

    /// The config files that hold an agent's hooks, in the order their hooks are listed.
    static func sources(_ agent: AgentKind) -> [ConfigTarget] {
        ConfigTarget.allCases.filter { $0.hookAgent == agent }
    }

    /// Every hook of `agent`, at most `maxHooks`: file by file, events in name order, then
    /// in the file's order. A file that is missing, too large or not JSON holds none, and
    /// an entry that is not well formed (no command, a command or an event name over its
    /// limit) is left out.
    static func hooks(_ agent: AgentKind, roots: AgentConfigRoots) -> [HookEntry] {
        var entries: [HookEntry] = []
        for source in sources(agent) {
            for hook in listed(in: source, roots: roots) {
                guard entries.count < maxHooks else { return entries }
                entries.append(HookEntry(
                    agent: agent, event: hook.event, matcher: hook.matcher, command: hook.command, timeout: hook.timeout,
                    source: source, index: entries.count))
            }
        }
        return entries
    }

    /// A hook as one file lists it.
    private typealias Listed = (event: String, matcher: String?, command: String, timeout: Int?)

    /// The well-formed hooks of one file: `hooks` → event → groups → `hooks` → `command`.
    private static func listed(in source: ConfigTarget, roots: AgentConfigRoots) -> [Listed] {
        guard case .success(let data) = roots.read(source), let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let events)? = json["hooks"]
        else { return [] }
        return events.sorted { $0.key < $1.key }.flatMap { event, groups -> [Listed] in
            guard !event.isEmpty, event.utf8.count <= maxEventBytes, case .array(let groups) = groups else { return [] }
            return groups.flatMap { group in listed(in: group, event: event) }
        }
    }

    private static func listed(in group: JSONValue, event: String) -> [Listed] {
        guard case .array(let hooks)? = group["hooks"] else { return [] }
        let matcher = group["matcher"]?.stringValue.flatMap { $0.utf8.count <= maxMatcherBytes ? $0 : nil }
        return hooks.compactMap { hook in
            guard let command = hook["command"]?.stringValue, !command.isEmpty, command.utf8.count <= maxCommandBytes else { return nil }
            return (event, matcher, command, ProjectReadTools.int(hook["timeout"]))
        }
    }

    // MARK: - Commands

    /// The words of a command as a shell would split them, simply: spaces separate, single
    /// and double quotes group, a backslash outside single quotes takes the next character.
    /// Nothing is expanded. A quote that never closes drops the word it opened.
    static func words(of command: String) -> [String] {
        guard command.utf8.count <= maxCommandBytes else { return [] }
        var words: [String] = []
        var word = ""
        var isOpen = false
        var quote: Character?
        var characters = command.makeIterator()
        while let character = characters.next() {
            if let open = quote {
                if character == open {
                    quote = nil
                } else if character == "\\", open == "\"", let next = characters.next() {
                    word.append(next)
                } else {
                    word.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                isOpen = true
            } else if character == "\\", let next = characters.next() {
                word.append(next)
                isOpen = true
            } else if character.isWhitespace {
                if isOpen { words.append(word) }
                word = ""
                isOpen = false
            } else {
                word.append(character)
                isOpen = true
            }
        }
        if isOpen, quote == nil { words.append(word) }
        return words
    }

    static let pathPrefixes = ["/", "~/", "$HOME/", "${HOME}/", "$CLAUDE_PROJECT_DIR/", "${CLAUDE_PROJECT_DIR}/", "./", ".claude/"]

    /// The words of a command that are written as file paths (`pathPrefixes`), as written,
    /// at most `maxScriptPaths`. `AgentConfigRoots.expand` makes them absolute.
    static func scriptPaths(in command: String) -> [String] {
        Array(words(of: command).filter { word in pathPrefixes.contains(where: word.hasPrefix) }.prefix(maxScriptPaths))
    }

    /// The word a command runs: the first that is not a `NAME=value` assignment.
    static func program(of command: String) -> String? {
        words(of: command).first { word in
            let name = word.prefix { $0 != "=" }
            return name.count == word.count || name.isEmpty || !name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        }
    }

    // MARK: - Scripts

    /// Where the script files hooks name really lie: only files with one of
    /// `scriptExtensions`, so `cat ~/notes.txt` in a hook makes nothing readable. A hook in
    /// the user's config may name such a file anywhere the doctor may read; a hook in a
    /// project's config only inside that project, so a repository cannot point the doctor
    /// at a file elsewhere in the home.
    static func namedScripts(roots: AgentConfigRoots) -> Set<String> {
        var named: Set<String> = []
        for hook in hooks(.claude, roots: roots) + hooks(.codex, roots: roots) {
            for written in scriptPaths(in: hook.command) {
                guard let path = roots.expand(written), case .success(let resolved) = roots.resolve(path),
                      scriptExtensions.contains(fileExtension(resolved))
                else { continue }
                // A project's target exists only with a project.
                if hook.source.isProjectScope, let project = roots.project, !resolved.hasPrefix(project + "/") { continue }
                named.insert(resolved)
            }
        }
        return named
    }

    /// The text of a script a hook runs, every line redacted (`shown`): at
    /// most `maxScriptLines` lines and `maxScriptBytes`. Allowed only when the resolved
    /// path is a regular UTF-8 text file of at most `maxScriptFileBytes` that lies under a
    /// hook folder (`AgentConfigRoots.hookScriptRoots`) or is named by a hook command
    /// (`namedScripts`), and is not a file that is never read (`AgentConfigRoots.isForbidden`,
    /// `unreadableNames`).
    static func readableScript(_ path: String, roots: AgentConfigRoots) -> Result<String, ToolRefusal> {
        guard let written = roots.expand(path), !roots.isForbidden(written) else { return .failure(neverRead) }
        let resolved: String
        switch roots.resolve(written) {
        case .success(let real): resolved = real
        case .failure(.missing): return .failure(notFound)
        case .failure: return .failure(neverRead)
        }
        guard !isUnreadable(written), !isUnreadable(resolved) else { return .failure(neverRead) }
        let folders = roots.hookScriptRoots().compactMap(ProjectFiles.realPath)
        guard folders.contains(where: { resolved.hasPrefix($0 + "/") }) || namedScripts(roots: roots).contains(resolved) else {
            return .failure(notAHookScript)
        }
        switch roots.read(resolved, maxBytes: maxScriptFileBytes) {
        case .failure(.tooLarge): return .failure(tooLarge)
        case .failure: return .failure(notText)
        case .success(let data):
            guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .failure(notText) }
            // A hook's data file is not a script: a JSON file keeps its keys only.
            return .success(shown(text, keysOnly: resolved.lowercased().contains(".json")))
        }
    }

    private static func isUnreadable(_ path: String) -> Bool {
        unreadableNames.contains((path as NSString).lastPathComponent.lowercased())
    }

    /// A script's text for the model: cleaned, then redacted line by line
    /// (`ConfigRedactor.redact(lines:with:)` with `redactLine`, or `keysOnly` for a JSON
    /// file), then bounded.
    static func shown(_ text: String, keysOnly: Bool = false) -> String {
        guard !text.isEmpty else { return "(empty)" }
        var lines = SupervisorText.clean(text, maxBytes: .max).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let endsWithNewline = lines.last == ""
        if endsWithNewline { lines.removeLast() }
        var kept = ConfigRedactor.redact(lines: Array(lines.prefix(maxScriptLines)), with: keysOnly ? ConfigRedactor.keysOnly : ConfigRedactor.redactLine)
        if lines.count > maxScriptLines {
            kept.append("… \(lines.count - maxScriptLines) more lines not shown")
        } else if endsWithNewline {
            kept.append("")
        }
        return SupervisorText.bounded(kept.joined(separator: "\n"), maxBytes: maxScriptBytes)
    }
}
