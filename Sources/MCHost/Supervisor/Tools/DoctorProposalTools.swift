import Foundation
import MCProtocol

/// The doctor's proposals (spec §15.3–15.4): a hook test the user runs, a config change the
/// user applies. Offered to the doctor run only (ruling R20).
///
/// `propose_hook_test` names a hook by its place in `list_hooks`; the proposal carries the
/// command and source file the host read from the config, never text of the model's (R26).
enum DoctorProposalTools {
    static let proposeHookTest = "propose_hook_test"
    /// UTF-8 bytes of a sample the doctor writes.
    static let maxSampleBytes = 4 << 10

    static let unknownHook = ToolRefusal("refused: no hook of that agent and event has that index; see list_hooks")
    static let badSample = ToolRefusal("refused: the sample must be one JSON object of at most 4 KiB")
    static let unshowable = ToolRefusal("refused: that hook's command holds characters a card cannot show")

    static let group = SupervisorToolGroup(
        name: "doctorProposal", tools: [hookTest],
        guidance: "To reproduce a hook failure call \(proposeHookTest); the user runs it and you get the result.")

    static let hookTest = SupervisorTool(
        name: proposeHookTest,
        description: "Propose running one of the user's hooks on the Studio with a sample input, to reproduce a failure. "
            + "Name it by agent, event and its index in list_hooks. The user sees the exact command and sample and runs "
            + "it; you then get its exit status, output and the host's verdict.",
        inputSchema: SupervisorTool.schema(
            ["agent": SupervisorTool.string("claude or codex"), "event": SupervisorTool.string("The hook's event, as list_hooks shows it"),
             "hook": SupervisorTool.integer("The hook's index in list_hooks"),
             "sample": SupervisorTool.string("Optional: the JSON object the hook reads on stdin, at most 4 KiB")],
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
        guard let hook = HookCatalog.hooks(agent, roots: roots).first(where: { $0.index == Int(number) }), hook.event == event,
              let file = roots.path(of: hook.source)
        else { return .failure(unknownHook) }
        guard !SupervisorText.hasHiddenScalars(hook.command) else { return .failure(unshowable) }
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
        return .success(.hookTest(agent: agent, event: hook.event, command: hook.command, source: roots.tilde(file), sample: sample))
    }

    /// The doctor's sample as the card shows it and the hook gets it: one JSON object,
    /// re-written compact with sorted keys, at most `maxSampleBytes` before and after, with
    /// no character a card cannot show. Nil for anything else.
    static func checkedSample(_ text: String) -> String? {
        guard text.utf8.count <= maxSampleBytes,
              case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        else { return nil }
        let sample = HookReplyShape.encode(.object(fields))
        return sample.utf8.count <= maxSampleBytes && !SupervisorText.hasHiddenScalars(sample) ? sample : nil
    }

    /// Where a hook test's hook is configured now.
    enum Place: Equatable, Sendable {
        /// A file of the user's home folder.
        case user
        /// A file of this project.
        case project(String)
    }

    /// Where `agent`'s config still lists a hook of `event` running exactly `command` from
    /// the file written `source`; nil when no config does any more, or there is no home
    /// folder. The user's files are tried first, then each listed project's, as the proposal
    /// may have come from a turn with any of them attached.
    static func place(
        agent: AgentKind, event: String, command: String, source: String, home: String, projects: [String]
    ) -> Place? {
        let candidates: [String?] = [nil] + projects
        for project in candidates {
            guard let roots = AgentConfigRoots.resolved(home: home, project: project) else { return nil }
            let found = HookCatalog.hooks(agent, roots: roots).contains { hook in
                hook.event == event && hook.command == command && roots.path(of: hook.source).map(roots.tilde) == source
            }
            if found { return project.map(Place.project) ?? .user }
        }
        return nil
    }
}
