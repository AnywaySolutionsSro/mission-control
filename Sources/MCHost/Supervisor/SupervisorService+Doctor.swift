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
    static let hookChanged = DoctorProposalTools.changed.reason
    /// The label of the host's result message: it marks a continuation of the diagnosis.
    static let hookTestLabel = "Hook test"

    /// Runs the hook test that global message `messageId` proposes with `tests`. Answers with
    /// a refusal, or nothing: the proposal comes back to the panel's subscribers marked as
    /// run (`started`), then the result as a thread message.
    func runHookTest(_ messageId: UUID, with tests: HookTestRunner, client: ClientOutbox?) async -> [ServerMessage] {
        let listed = await listedProjects()
        // From the lookup to the record of the run nothing suspends: a second click finds it ran.
        let test: (message: ThreadMessage, spec: HookTestSpec, hook: DoctorProposalTools.Resolved)
        switch hookTest(messageId, projects: listed) {
        case .success(let found): test = found
        case .failure(let refusal): return [.error(refusal.reason)]
        }
        let start = ProposalStart(sessionId: "", at: clock())
        do {
            try ledger.recordStart(messageId, kind: .message, projectPath: Self.globalKey, sessionId: start.sessionId, at: start.at)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        broadcast(.threadMessage(test.message.with(started: start)), to: Self.globalKey)
        let spec = test.spec
        let result = await tests.run(command: test.hook.command, sample: spec.sample, agent: spec.agent, event: spec.event)
        let project = test.hook.project.flatMap { path in listed.first { $0.path == path } }
        return await post(result, of: spec, project: project, client: client)
    }

    /// What a hook test message proposes: its command as shown (redacted).
    struct HookTestSpec: Equatable, Sendable {
        let agent: AgentKind
        let event: String
        let command: String
        let source: String
        let sample: String
        var projectFile = false
    }

    /// The hook test global message `messageId` proposes, if it is one.
    private func storedHookTest(_ messageId: UUID) throws -> (message: ThreadMessage, spec: HookTestSpec)? {
        guard let message = try ledger.globalThread().first(where: { $0.id == messageId }), message.role == .supervisor,
              case .hookTest(let agent, let event, let command, let source, let sample, let projectFile)? = message.action
        else { return nil }
        return (message, HookTestSpec(agent: agent, event: event, command: command, source: source, sample: sample, projectFile: projectFile))
    }

    /// What a laptop's proof for running `messageId`'s hook test must sign: the content the
    /// host stored with the message. Nil when the message proposes no hook test (or cannot be read).
    func hookTestStatement(_ messageId: UUID) -> PresenceStatement? {
        guard let spec = (try? storedHookTest(messageId))??.spec else { return nil }
        return .hookTest(
            messageId: messageId, agent: spec.agent, event: spec.event, source: spec.source, command: spec.command,
            sample: spec.sample, projectFile: spec.projectFile)
    }

    /// The test of `messageId` and its hook as the config has it now, or why it cannot run.
    private func hookTest(_ messageId: UUID, projects: [ProjectInfo])
        -> Result<(message: ThreadMessage, spec: HookTestSpec, hook: DoctorProposalTools.Resolved), ToolRefusal>
    {
        let stored: (message: ThreadMessage, spec: HookTestSpec)?
        let starts: [UUID: ProposalStart]
        do {
            stored = try storedHookTest(messageId)
            starts = try ledger.starts(projectPath: Self.globalKey)
        } catch {
            return .failure(ToolRefusal(HostErrorText.storeFailure))
        }
        guard let (message, spec) = stored else { return .failure(ToolRefusal(Self.unknownHookTest)) }
        guard starts[messageId] == nil else { return .failure(ToolRefusal(Self.hookTestRan)) }
        return DoctorProposalTools.resolve(
            agent: spec.agent, event: spec.event, shown: spec.command, source: spec.source, projectFile: spec.projectFile,
            home: home, projects: projects.map(\.path)
        ).map { (message, spec, $0) }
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
        if result.timedOut { return "killed after \(HookTestLimits.timeoutSeconds) s (timed out)" }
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
