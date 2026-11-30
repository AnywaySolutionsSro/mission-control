import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// CDX1: a start or a resume is answered to the client that asked: `sessionStarted` once its
/// agent runs, or a failure with its coded reason in plain words (never the agent's own text).
@Suite(.timeLimit(.minutes(1))) struct StartOutcomeEngineTests {
    static func codexStart(_ h: EngineHarness, mode: PermissionMode = .bypass) -> ClientMessage {
        .startSession(projectPath: h.project, prompt: "Tidy the gallery grid spacing", permissionMode: mode, agent: .codex, title: "Grid polish")
    }

    @Test func aStartedSessionIsNamedToTheClientThatAskedForIt() async throws {
        let h = try await stubHarness([StubAgent()])
        defer { h.cleanup() }
        let reply = await h.engine.handle(Self.codexStart(h, mode: .rules))
        #expect(reply == [.sessionStarted(sessionId: DriveScripts.sessionId(1), projectPath: h.project)])
    }

    @Test func aFolderCodexDoesNotTrustIsSaidInPlainWordsAndRolledBack() async throws {
        let stub = StubAgent()
        stub.startFailure = .refused(CodexSession.untrustedFolder)
        let h = try await stubHarness([stub])
        defer { h.cleanup() }
        await h.engine.useProjectHome(URL(fileURLWithPath: h.project).deletingLastPathComponent().path)
        let request = Self.codexStart(h)
        let reply = await h.engine.handle(request)
        let expected = HostError(.failed, message: "Codex doesn't trust ~/demo, so it refuses Allow everything there.", reason: .untrustedFolder)
        #expect(reply == [.failure(expected)])
        #expect(await h.sessions().isEmpty)
        // Without a launch record (a session unknown to the store) the project is the folder.
        #expect(await h.engine.launchFolder(of: "none", else: "/fallback") == "/fallback")
        // On the wire it names the request and its folder, and keeps its reason.
        guard case .failure(let sent) = reply[0].answering(request) else { return #expect(Bool(false)) }
        #expect(sent.reason == .untrustedFolder && sent.subject?.request == RequestName.startSession && sent.subject?.path == h.project)
        // A client without structured errors reads the same words.
        #expect(reply[0].forClient(structuredErrors: false) == .error(expected.message))
    }

    @Test func everyStartFailureCarriesItsReason() async throws {
        let cases: [(AgentFailure, StartFailureReason, String)] = [
            (.apiKeyInUse, .apiKeyInUse, "could not start session: This session would bill an API key, so it was stopped."),
            (.versionUnsupported(found: "0.1.0", supported: "0.172"), .unsupportedVersion,
             "could not start session: This version of the agent is not supported. Octopod supports 0.172."),
            (.handshakeFailed(CodexSession.notSignedIn), .signInRequired, "could not start session: Codex is not signed in on the Studio."),
            (.timedOut("initialize"), .agentFailed, "could not start session: The agent did not answer in time."),
            (.refused("other"), .agentFailed, "could not start session: The agent refused the request."),
        ]
        for (failure, reason, message) in cases {
            let stub = StubAgent()
            stub.startFailure = failure
            let h = try await stubHarness([stub])
            defer { h.cleanup() }
            #expect(await h.engine.handle(Self.codexStart(h)) == [.failure(HostError(.failed, message: message, reason: reason))])
        }
        #expect(HostEngine.startFailureReason(HostEngine.WorktreeFailure(message: "x")) == .worktree)
        #expect(HostEngine.startFailureDetail(HostEngine.WorktreeFailure(message: "x")) == ": x")
        #expect(HostEngine.startFailureReason(CancellationError()) == .agentFailed)
        #expect(HostEngine.startFailureDetail(CancellationError()) == "")
    }

    /// The owner's case: resuming a Codex conversation in a folder Codex does not trust.
    /// Every mode resumes except Allow everything, which is refused with the reason.
    @Test(arguments: PermissionMode.allCases)
    func resumingInAnUntrustedFolder(_ mode: PermissionMode) async throws {
        let stub = StubAgent()
        if mode == .bypass { stub.startFailure = .refused(CodexSession.untrustedFolder) }
        try await withLifecycle(drivers: StubDrivers([stub]).drivers) { h in
            try Self.saveCodexRollout(h)
            await h.engine.useProjectHome(URL(fileURLWithPath: h.projectPath).deletingLastPathComponent().path)
            _ = await h.engine.handle(.listAgents)
            _ = await h.engine.handle(.listConversations(projectPath: h.projectPath))
            let reply = await h.engine.handle(.resumeConversation(
                projectPath: h.projectPath, agent: .codex, conversationId: Fake.codexThread, permissionMode: mode))
            if mode == .bypass {
                #expect(reply == [.failure(HostError(
                    .failed, message: "Codex doesn't trust ~/demo, so it refuses Allow everything there.", reason: .untrustedFolder))])
                #expect(try h.store.sessions().isEmpty)
            } else {
                let session = try #require(try h.store.sessions().first)
                #expect(reply == [.sessionStarted(sessionId: session.id, projectPath: h.projectPath)])
                #expect(session.permissionMode == mode)
            }
        }
    }

    @Test func aResumeThatFailsOtherwiseSaysWhy() async throws {
        let stub = StubAgent()
        stub.startFailure = .timedOut("thread/resume")
        try await withLifecycle(drivers: StubDrivers([stub]).drivers) { h in
            try Self.saveCodexRollout(h)
            _ = await h.engine.handle(.listAgents)
            _ = await h.engine.handle(.listConversations(projectPath: h.projectPath))
            let reply = await h.engine.handle(.resumeConversation(
                projectPath: h.projectPath, agent: .codex, conversationId: Fake.codexThread, permissionMode: .rules))
            #expect(reply == [.failure(HostError(
                .failed, message: "could not resume the conversation: The agent did not answer in time.", reason: .agentFailed))])
        }
    }

    static func saveCodexRollout(_ h: LifecycleHarness) throws {
        let dir = h.home + "/.codex/sessions/2026/11/28"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(#"{"type":"session_meta","payload":{"id":"\#(Fake.codexThread)","cwd":"\#(h.projectPath)"}}"#.utf8)
            .write(to: URL(fileURLWithPath: dir + "/rollout-2026-11-28T10-00-00-\(Fake.codexThread).jsonl"))
    }
}
