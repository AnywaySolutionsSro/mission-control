import Foundation
import MCProtocol
import Testing
@testable import MCHost

private extension ServerMessage {
    var inventory: [AgentStatus]? {
        if case .agentInventory(let statuses) = self { return statuses }
        return nil
    }

    var lifecycle: SessionLifecycleState? {
        if case .sessionLifecycle(let state) = self { return state }
        return nil
    }
}

private func typed(_ name: String, _ text: String) -> [[String]] {
    LifecycleHarness.typed(name, text)
}

@Suite struct LifecycleDisabledTests {
    @Test func withoutLifecycleEveryRequestIsRefused() async throws {
        try await withHarness { h in
            let recorder = await h.subscribe()
            for message: ClientMessage in [
                .listAgents, .listConversations(projectPath: h.projectPath), .restartSession(sessionId: "s"),
                .setSessionModel(sessionId: "s", model: "opus", effort: nil), .beginLogin(agent: .claude),
                .submitLoginCode(agent: .claude, code: "abcdefgh"), .cancelLogin(agent: .claude), .updateAgent(agent: .codex),
                .resumeConversation(projectPath: h.projectPath, agent: .claude, conversationId: Fake.claudeId),
            ] {
                #expect(await h.engine.handle(message) == [.error("agent management not available")])
            }
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.stopFailure, payload: ["error": .string("authentication_failed")]))
            await h.engine.lifecycleTick()
            #expect(await h.engine.lifecycleGreeting().isEmpty)
            #expect(recorder.messages.allSatisfy { if case .event = $0 { true } else { false } })
        }
    }

    @Test func startSessionStillValidatesModelAndEffort() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, model: "gpt-9"))
                == [.error("unknown model")])
            #expect(await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: nil, model: "opus", effort: "high")).isEmpty)
            let id = try #require(try h.store.sessions().first?.id)
            #expect(h.recorder.specs.map(\.model) == ["opus"])
            #expect(h.recorder.specs.map(\.effort) == ["high"])
            #expect(h.recorder.specs.map(\.conversation) == [.new(id: id)])
            #expect(try h.store.launchRecord(sessionId: id)?.model == "opus")
            #expect(try h.store.launchRecord(sessionId: id)?.effort == "high")
        }
    }
}

@Suite struct LifecycleInventoryTests {
    @Test func listAgentsProbesAndAnnounces() async throws {
        try await withLifecycle(defaults: (.codex, AgentDefaults(model: "opus"), AgentDefaults(effort: "low"))) { h in
            let recorder = await h.subscribe()
            let replies = await h.engine.handle(.listAgents)
            let statuses = try #require(replies.first?.inventory)
            #expect(statuses.map(\.agent) == [.claude, .codex])
            #expect(statuses[0].version == "2.1.332" && statuses[0].loggedIn == true && !statuses[0].isDefault)
            #expect(statuses[0].defaultModel == "opus" && statuses[0].updateAvailable == nil)
            #expect(statuses[1].isDefault && statuses[1].defaultEffort == "low" && statuses[1].latestVersion == "0.173.0")
            #expect(statuses[1].models.map(\.id) == ["gpt-6.2-sol"])
            #expect(await recorder.waitForMessage { $0.inventory != nil })
            // A new client catches up; an unchanged inventory is not sent again.
            let later = await h.subscribe()
            #expect(await later.waitForMessage { $0.inventory == statuses })
            _ = await h.engine.handle(.listAgents)
            try await Task.sleep(for: .milliseconds(20))
            #expect(recorder.messages.filter { $0.inventory != nil }.count == 1)
        }
    }

    @Test func listConversationsServesScannedProjectsOnly() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handle(.listConversations(projectPath: "/etc")) == [.error("unknown project")])
            #expect(await h.engine.handle(.listConversations(projectPath: h.projectPath))
                == [.conversations(projectPath: h.projectPath, items: [])])
        }
    }

    @Test func startSessionUsesTheDefaultsAndRecordsTheLaunch() async throws {
        try await withLifecycle(defaults: (nil, AgentDefaults(model: "sonnet", effort: "low"), nil)) { h in
            _ = await h.engine.handle(.listAgents)
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
            let id = try #require(try h.store.sessions().first?.id)
            #expect(h.recorder.specs.map(\.model) == ["sonnet"])
            #expect(h.recorder.specs.map(\.effort) == ["low"])
            // The version is the one the agent reported at its handshake.
            #expect(await eventually {
                (try? h.launch(id)) == SessionLaunch(sessionId: id, model: "sonnet", effort: "low", launchedVersion: "2.1.332")
            })
        }
    }

    @Test func invalidDefaultsAreDropped() async throws {
        try await withLifecycle(defaults: (nil, AgentDefaults(model: "gpt-6"), nil)) { h in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
            let id = try #require(try h.store.sessions().first?.id)
            #expect(h.recorder.specs.map(\.model) == [nil])
            #expect(h.recorder.specs.map(\.conversation) == [.new(id: id)])
        }
    }

    @Test func theCodexThreadIsRecordedOnce() async throws {
        try await withLifecycle { h in
            try await h.addSession(id: "s-x", agent: .codex, launch: SessionLaunch(sessionId: "s-x"))
            await h.engine.noteConversation(of: "s-x", conversationId: "nope")
            #expect(try h.launch("s-x")?.conversationId == nil)
            await h.engine.noteConversation(of: "s-x", conversationId: Fake.codexThread.uppercased())
            await h.engine.noteConversation(of: "s-x", conversationId: Fake.codexThread)
            #expect(try h.launch("s-x")?.conversationId == Fake.codexThread)
            #expect(await h.engine.storedLaunch("none") == SessionLaunch(sessionId: "none"))
        }
    }
}

@Suite struct LifecycleResumeTests {
    private func request(_ h: LifecycleHarness, agent: AgentKind = .claude, id: String = Fake.claudeId, model: String? = nil)
        -> ClientMessage {
        .resumeConversation(projectPath: h.projectPath, agent: agent, conversationId: id, permissionMode: .bypass, model: model)
    }

    private func saveClaudeTranscript(_ h: LifecycleHarness) throws {
        let dir = h.home + "/.claude/projects/" + ConversationIndex.claudeDirectoryName(h.projectPath)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(#"{"type":"user","message":{"content":"hello there"}}"#.utf8).write(
            to: URL(fileURLWithPath: dir + "/" + Fake.claudeId + ".jsonl"))
    }

    private func saveCodexRollout(_ h: LifecycleHarness) throws {
        let dir = h.home + "/.codex/sessions/2026/11/28"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(#"{"type":"session_meta","payload":{"id":"\#(Fake.codexThread)","cwd":"\#(h.projectPath)"}}"#.utf8)
            .write(to: URL(fileURLWithPath: dir + "/rollout-2026-11-28T10-00-00-\(Fake.codexThread).jsonl"))
    }

    @Test func refusals() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handle(request(h, agent: .unknown)) == [.error("unknown agent")])
            #expect(await h.engine.handle(request(h, id: "x")) == [.error("invalid conversation")])
            #expect(await h.engine.handle(.resumeConversation(projectPath: "/tmp", agent: .claude, conversationId: Fake.claudeId))
                == [.error("unknown project")])
            #expect(await h.engine.handle(request(h)) == [.error("unknown conversation")])
            try saveClaudeTranscript(h)
            #expect(await h.engine.handle(request(h, model: "gpt")) == [.error("unknown model")])
            try await h.addSession()
            #expect(await h.engine.handle(request(h)) == [.error("conversation already open")])
        }
    }

    @Test func claudeResumesUnderTheConversationsId() async throws {
        try await withLifecycle { h in
            try saveClaudeTranscript(h)
            let listed = await h.engine.handle(.listConversations(projectPath: h.projectPath))
            guard case .conversations(_, let items) = try #require(listed.first) else { Issue.record("no list"); return }
            #expect(items.map(\.firstPrompt) == ["hello there"])
            #expect(await h.engine.handle(request(h, id: Fake.claudeId.uppercased(), model: "haiku")).isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.id == Fake.claudeId && session.permissionMode == .bypass && session.status == .idle)
            #expect(session.drive == .structured)
            // The agent is started by its driver on that conversation: no tmux session, no settings file.
            let spec = try #require(h.recorder.specs.first)
            #expect(spec.conversation == .resume(id: Fake.claudeId))
            #expect(spec.model == "haiku" && spec.mode == .bypass && spec.workingDirectory.path == h.projectPath)
            #expect(h.tmux.calls.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: h.paths.settingsDir.appendingPathComponent(session.id + ".json").path))
            #expect(try h.launch()?.conversationId == Fake.claudeId)
            #expect(await h.engine.handle(request(h, id: Fake.claudeId)) == [.error("conversation already open")])
        }
    }

    @Test func codexResumesItsThread() async throws {
        try await withLifecycle { h in
            try saveCodexRollout(h)
            _ = await h.engine.handle(.listAgents)
            #expect(await h.engine.handle(request(h, agent: .codex, id: Fake.codexThread)).isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.agent == .codex && session.id != Fake.codexThread && session.drive == .structured)
            #expect(h.recorder.specs.map(\.conversation) == [.resume(id: Fake.codexThread)])
            #expect(h.tmux.calls.isEmpty)
            #expect(try h.store.session(conversationId: Fake.codexThread) == session.id)
            #expect(await h.engine.handle(request(h, agent: .codex, id: Fake.codexThread)) == [.error("conversation already open")])
        }
    }

    @Test func aFailedResumeLeavesNothingBehind() async throws {
        // No driver for the agent: the launch fails after the session was stored.
        try await withLifecycle(drivers: [:]) { h in
            try saveClaudeTranscript(h)
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(request(h)) == [.error("could not resume the conversation")])
            #expect(try h.store.sessions().isEmpty)
            #expect(await recorder.waitFor { $0.contains(.sessionRemoved(id: Fake.claudeId)) })
            #expect(h.tmux.calls.isEmpty)
            // And so does a session that cannot even be stored.
            try h.store.rawDatabase.execute(
                "CREATE TRIGGER fail_sessions BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'broken'); END")
            #expect(await h.engine.handle(request(h)) == [.error("could not resume the conversation")])
        }
    }

}
