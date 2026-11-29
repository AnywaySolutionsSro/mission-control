import Foundation
import MCProtocol

/// The doctor's hook tests (spec §15.3): the user's click on a "Proposed test" card runs the
/// hook the card names, once, the result goes to the panel's thread as the host's message,
/// and the diagnosis continues with a doctor run that reads it, at most
/// `maxDoctorContinuations` times after the user's last message.
///
/// The test is looked up by its message: the client sends only the id, so what runs is what
/// the host stored and the card showed (ruling R23). It runs only if the config still lists
/// that command for that event in that file (R26).
extension SupervisorService {
    static let unknownHookTest = "unknown hook test"
    static let hookTestRan = "this test already ran"
    static let hookChanged = "the hook changed since this was proposed"
    /// The label of the host's result message: it marks a continuation of the diagnosis.
    static let hookTestLabel = "Hook test"

    /// Runs the hook test that global message `messageId` proposes with `tests`. Answers with
    /// a refusal, or nothing: the result reaches the panel's subscribers as a thread message.
    func runHookTest(_ messageId: UUID, with tests: HookTestRunner, client: ClientOutbox?) async -> [ServerMessage] {
        let listed = await listedProjects()
        // From the lookup to the record of the run nothing suspends: a second click finds it ran.
        let test: (spec: HookTestSpec, place: DoctorProposalTools.Place)
        switch hookTest(messageId, projects: listed) {
        case .success(let found): test = found
        case .failure(let refusal): return [.error(refusal.reason)]
        }
        do {
            try ledger.recordStart(messageId, kind: .message, projectPath: Self.globalKey, sessionId: "", at: clock())
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        let spec = test.spec
        let result = await tests.run(command: spec.command, sample: spec.sample, agent: spec.agent, event: spec.event)
        let project: ProjectInfo? = if case .project(let path) = test.place { listed.first { $0.path == path } } else { nil }
        return await post(result, of: spec, project: project, client: client)
    }

    /// What a hook test message proposes.
    struct HookTestSpec: Equatable, Sendable {
        let agent: AgentKind
        let event: String
        let command: String
        let source: String
        let sample: String
    }

    /// The test of `messageId` and where its hook is configured, or why it cannot run.
    private func hookTest(_ messageId: UUID, projects: [ProjectInfo])
        -> Result<(spec: HookTestSpec, place: DoctorProposalTools.Place), ToolRefusal>
    {
        let thread: [ThreadMessage]
        let starts: [UUID: ProposalStart]
        do {
            thread = try ledger.globalThread()
            starts = try ledger.starts(projectPath: Self.globalKey)
        } catch {
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
        guard let message = thread.first(where: { $0.id == messageId }), message.role == .supervisor,
              case .hookTest(let agent, let event, let command, let source, let sample)? = message.action
        else { return .failure(ToolRefusal(Self.unknownHookTest)) }
        guard starts[messageId] == nil else { return .failure(ToolRefusal(Self.hookTestRan)) }
        guard let place = DoctorProposalTools.place(
            agent: agent, event: event, command: command, source: source, home: home, projects: projects.map(\.path))
        else { return .failure(ToolRefusal(Self.hookChanged)) }
        return .success((HookTestSpec(agent: agent, event: event, command: command, source: source, sample: sample), place))
    }

    /// Posts the result and, unless the diagnosis has continued `maxDoctorContinuations`
    /// times since the user last wrote, starts the doctor run that reads it.
    private func post(_ result: HookTestRunner.Result, of spec: HookTestSpec, project: ProjectInfo?, client: ClientOutbox?) async
        -> [ServerMessage]
    {
        let message = ThreadMessage(
            id: UUID(), projectPath: Self.globalKey, role: .supervisor, body: Self.resultBody(result, of: spec), at: clock(),
            ideaId: nil, contextLabel: Self.hookTestLabel)
        let thread: [ThreadMessage]
        let running: [SessionInfo]
        do {
            try ledger.insertGlobal(message, context: nil, runId: nil)
            thread = try ledger.globalThread()
            running = try sessions.sessions()
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        broadcast(.threadMessage(message), to: Self.globalKey)
        guard Self.continuations(in: thread) <= Self.maxDoctorContinuations else { return [] }
        if let refusal = await refusal(path: Self.globalKey, origin: .onDemand) { return [.error(refusal)] }
        let turn = GlobalTurn(
            message: message, context: SupervisorContext(area: .doctor, projectPath: project?.path, excerpt: ""), project: project,
            earlier: thread.filter { $0.id != message.id }, sessions: running, decisions: [], kind: .doctor)
        return launchGlobal(turn, client: client)
    }

    /// The host's results since the user's last message: each one continued, or would
    /// continue, the diagnosis once.
    static func continuations(in thread: [ThreadMessage]) -> Int {
        thread.reversed().prefix { $0.role != .user }.filter { $0.role == .supervisor && $0.contextLabel == hookTestLabel }.count
    }

    // MARK: - The result message

    /// The result as Markdown: what ran (its command redacted), how it ended, the host's
    /// verdict, then stdout and stderr in code blocks no output can close. Within
    /// `maxThreadMessageBytes`: stderr gets what stdout left.
    static func resultBody(_ result: HookTestRunner.Result, of spec: HookTestSpec) -> String {
        let head = [
            "**Hook test** · " + spec.agent.rawValue + " · " + ConfigRedactor.shownName(spec.event) + " · "
                + ConfigRedactor.hideTokens(SupervisorText.line(spec.source, maxBytes: 400)),
            "Command: " + ConfigRedactor.shownText(spec.command),
            ending(result),
            "Verdict: " + result.verdict,
        ].joined(separator: "\n")
        let out = head + "\n\nstdout:\n" + block(result.stdout)
        let left = maxThreadMessageBytes - out.utf8.count - 64
        return out + "\n\nstderr:\n" + block(SupervisorText.bounded(result.stderr, maxBytes: max(left, 0)))
    }

    /// "exit 0 · 0.42 s", "killed after 10 s", or that it did not start.
    static func ending(_ result: HookTestRunner.Result) -> String {
        if result.timedOut { return "killed after 10 s (timed out)" }
        guard let status = result.status else { return "did not run" }
        return "exit \(status) · " + String(format: "%.2f s", result.seconds)
    }

    /// `text` in a fenced code block whose fence is longer than any run of backticks in it;
    /// "(nothing)" for empty output.
    static func block(_ text: String) -> String {
        guard !text.isEmpty else { return "(nothing)" }
        var longest = 0
        var run = 0
        for character in text {
            run = character == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + "\n" + text + (text.hasSuffix("\n") ? "" : "\n") + fence
    }
}
