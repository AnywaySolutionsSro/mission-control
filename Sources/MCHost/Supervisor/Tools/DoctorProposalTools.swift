import Foundation
import MCProtocol

/// The doctor's proposals (spec §15.3–15.4): a hook test the user runs, a config change the
/// user applies (`DoctorProposalTools+ConfigChange.swift`). Offered to the doctor run only (ruling R20).
///
/// `propose_hook_test` names a hook by its place in `list_hooks`; the proposal carries the
/// command and source file the host read from the config, never text of the model's (R26).
enum DoctorProposalTools {
    static let proposeHookTest = "propose_hook_test"
    /// UTF-8 bytes of a sample the doctor writes.
    static let maxSampleBytes = 4 << 10

    static let unknownHook = ToolRefusal("refused: no hook of that agent and event has that index; see list_hooks")
    static let badSample = ToolRefusal("refused: the sample must be one JSON object of at most 4 KiB, with relative paths only (its cwd becomes the run folder)")
    static let unshowable = ToolRefusal("refused: that hook's command holds characters a card cannot show")

    static let group = SupervisorToolGroup(
        name: "doctorProposal", tools: [hookTest, configChange],
        guidance: "To reproduce a hook failure call \(proposeHookTest); the user runs it and you get the result. "
            + configChangeGuidance)

    static let hookTest = SupervisorTool(
        name: proposeHookTest,
        description: "Propose running one of the user's hooks on the Studio with a sample input, to reproduce a failure. "
            + "Name it by agent, event and its index in list_hooks. The user sees the exact command and sample and runs "
            + "it; you then get its exit status, output and the host's verdict.",
        inputSchema: SupervisorTool.schema(
            ["agent": SupervisorTool.string("claude or codex"), "event": SupervisorTool.string("The hook's event, as list_hooks shows it"),
             "hook": SupervisorTool.integer("The hook's index in list_hooks"),
             "sample": SupervisorTool.string("Optional: the JSON object the hook reads on stdin, at most 4 KiB; relative paths only")],
            required: ["agent", "event", "hook"]),
        kinds: [.doctor], needsProject: false, worksInPanel: true, handler: .propose(propose(_:_:)))

    @Sendable static func propose(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard let agentName = input["agent"]?.stringValue, let event = input["event"]?.stringValue,
              case .number(let number)? = input["hook"], number.isFinite, number.rounded() == number, abs(number) < 1e6
        else { return .failure(DoctorReadTools.missingArguments) }
        guard let agent = AgentKind(rawValue: agentName), agent != .unknown else { return .failure(DoctorReadTools.unknownAgent) }
        guard let roots = AgentConfigRoots.resolved(home: context.home, project: context.files?.root) else {
            return .failure(DoctorReadTools.noHome)
        }
        let hooks = HookCatalog.hooks(agent, roots: roots)
        guard let hook = hooks.first(where: { $0.index == Int(number) }), hook.event == event, let file = roots.path(of: hook.source)
        else { return .failure(unknownHook) }
        guard !SupervisorText.hasHiddenScalars(hook.command) else { return .failure(unshowable) }
        guard !hook.source.isProjectScope || isTrusted(agent, roots: roots) else { return .failure(untrusted) }
        let shown = shownCommand(hook.command)
        guard hooks.filter({ $0.event == event && $0.source == hook.source && shownCommand($0.command) == shown }).count == 1 else {
            return .failure(ambiguous)
        }
        let sample: String
        switch input["sample"] {
        case nil, .null?:
            sample = HookReplyShape.defaultSample(agent: agent, event: event)
        case .string(let text)?:
            guard let checked = checkedSample(text) else { return .failure(badSample) }
            sample = checked
        default:
            return .failure(badSample)
        }
        return .success(.hookTest(
            agent: agent, event: hook.event, command: shown, source: roots.tilde(file), sample: sample,
            projectFile: hook.source.isProjectScope))
    }

    /// A command as a card shows it and a proposal stores it: line by line, with anything
    /// shaped like a secret redacted (`ConfigRedactor.redact`), newlines kept.
    static func shownCommand(_ command: String) -> String {
        ConfigRedactor.redact(command)
    }

    /// Whether the attached project's folder is trusted by `agent`'s own file: Claude Code's
    /// flag in `~/.claude.json`, Codex's `trust_level` in `config.toml`. Unrecorded is not.
    static func isTrusted(_ agent: AgentKind, roots: AgentConfigRoots) -> Bool {
        let snapshot = McpCatalog.snapshot(roots: roots)
        return (agent == .claude ? snapshot.claudeTrusted : snapshot.codexTrusted) == true
    }

    /// The doctor's sample as the card shows it and the hook gets it: one JSON object,
    /// re-written compact with sorted keys, at most `maxSampleBytes` before and after, with
    /// no character a card cannot show, and no path but relative ones (`namesNoPlace`; its
    /// top-level `cwd` is replaced by the run folder at the run). Nil for anything else.
    static func checkedSample(_ text: String) -> String? {
        guard text.utf8.count <= maxSampleBytes,
              case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
              fields.allSatisfy({ name, value in namesNoPlace(.string(name)) && (name == "cwd" || namesNoPlace(value)) })
        else { return nil }
        let sample = HookReplyShape.encode(.object(fields))
        return sample.utf8.count <= maxSampleBytes && !SupervisorText.hasHiddenScalars(sample) ? sample : nil
    }

    /// What a sample's string may never hold: the home folder, a variable, a file URL, a
    /// climb out of the working folder.
    static let placeMarkers = ["~", "$", "file:", ".."]

    /// Whether `value` (every key and string in it) names no place outside the working
    /// folder: no absolute path anywhere in a string (also inside a command or after
    /// `--out=`), none of `placeMarkers`. `http://` and `https://` addresses are not paths.
    static func namesNoPlace(_ value: JSONValue) -> Bool {
        switch value {
        case .string(let text):
            let lowered = text.lowercased()
            return !placeMarkers.contains { lowered.contains($0) } && !hasAbsolutePath(text)
        case .array(let items): return items.allSatisfy(namesNoPlace)
        case .object(let members): return members.allSatisfy { namesNoPlace(.string($0.key)) && namesNoPlace($0.value) }
        default: return true
        }
    }

    /// Whether `text` holds a `/` that starts a path: one at the start, or after anything but
    /// a letter, digit, `.`, `-` or `_` (so `a/b` and `./b` are relative, `x /b`, `=/b`, `"/b`
    /// are not).
    static func hasAbsolutePath(_ text: String) -> Bool {
        let addresses = text.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        var previous: Character?
        for character in addresses {
            if character == "/", !(previous.map { $0.isLetter || $0.isNumber || ".-_".contains($0) } ?? false) { return true }
            previous = character
        }
        return false
    }

    static let untrusted = ToolRefusal("refused: that hook comes from a project the agent does not trust, so it is not tested")
    static let ambiguous = ToolRefusal("refused: another hook of that event and file reads the same once redacted")
    static let changed = ToolRefusal("the hook changed since this was proposed")

    /// A hook test's hook as the config has it now: its real command, and the project whose
    /// file holds it (none for the user's own settings).
    struct Resolved: Equatable, Sendable {
        let command: String
        let project: String?
    }

    /// The one hook of `agent` and `event` in the file written `source` whose command reads
    /// as `shown` once redacted: in the user's files, or (`projectFile`) in a listed project
    /// that the agent trusts. Refused when none does any more (`changed`), when more than one
    /// does (`ambiguous`), or when the project is not trusted (`untrusted`), or without a home.
    static func resolve(
        agent: AgentKind, event: String, shown: String, source: String, projectFile: Bool, home: String, projects: [String]
    ) -> Result<Resolved, ToolRefusal> {
        let candidates: [String?] = projectFile ? projects : [nil]
        var found: [Resolved] = []
        var refusal = changed
        for project in candidates {
            guard let roots = AgentConfigRoots.resolved(home: home, project: project) else { return .failure(DoctorReadTools.noHome) }
            let targets = Set(HookCatalog.sources(agent).filter { $0.isProjectScope == projectFile && roots.path(of: $0).map(roots.tilde) == source })
            let matches = HookCatalog.hooks(agent, roots: roots).filter { hook in
                targets.contains(hook.source) && hook.event == event && shownCommand(hook.command) == shown
            }
            guard !matches.isEmpty else { continue }
            guard !projectFile || isTrusted(agent, roots: roots) else {
                refusal = untrusted
                continue
            }
            found += matches.map { Resolved(command: $0.command, project: project) }
        }
        guard found.count <= 1 else { return .failure(ambiguous) }
        return found.first.map(Result.success) ?? .failure(refusal)
    }
}
