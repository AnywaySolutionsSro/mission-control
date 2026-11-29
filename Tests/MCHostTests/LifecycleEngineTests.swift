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

@Suite struct LifecycleModelTests {
    @Test func refusals() async throws {
        try await withLifecycle { h in
            #expect(await h.engine.handle(.setSessionModel(sessionId: "s", model: nil, effort: nil)) == [.error("nothing to change")])
            #expect(await h.engine.handle(.setSessionModel(sessionId: "nope", model: "opus", effort: nil)) == [.error("unknown session")])
            try await h.addSession(status: .working)
            #expect(await h.engine.handle(.setSessionModel(sessionId: Fake.claudeId, model: "opus", effort: nil))
                == [.error("session is busy")])
            try await h.addSession(id: "w", status: .waitingOnMe)
            #expect(await h.engine.handle(.restartSession(sessionId: "w")) == [.error("session is busy")])
            try await h.addSession(id: "c", agent: .codex, launch: SessionLaunch(sessionId: "c"))
            #expect(await h.engine.handle(.setSessionModel(sessionId: "c", model: nil, effort: "high")) == [.error("choose a model too")])
            #expect(await h.engine.handle(.setSessionModel(sessionId: "c", model: "gpt-x", effort: nil))
                == [.error("unknown model or effort")])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.restartSession(sessionId: "c")) == [.error("store failure")])
        }
    }

    @Test func codexSwitchesWithItsSessionOnlyCommand() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(id: "c", agent: .codex, launch: SessionLaunch(sessionId: "c", model: "gpt-6.2-sol"))
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.setSessionModel(sessionId: "c", model: nil, effort: "high")).isEmpty)
            #expect(h.tmux.calls == typed(session.name, "/model gpt-6.2-sol --reasoning=high"))
            #expect(try h.launch("c") == SessionLaunch(sessionId: "c", model: "gpt-6.2-sol", effort: "high"))
            #expect(await recorder.waitForMessage { $0.lifecycle?.busy == true })
            #expect(await recorder.waitForMessage { $0.lifecycle == SessionLifecycleState(
                sessionId: "c", needsLogin: false, model: "gpt-6.2-sol", effort: "high", restartAvailable: false, busy: false) })
            #expect(HostEngine.codexModelCommand(LaunchChoice()) == "/model ")
        }
    }

    @Test func claudeEffortGoesThroughTheSlider() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, effort: "medium"))
            h.tmux.screens(session.name, ["❯ \n ◐ medium · /effort", "Effort\n low [medium] high", "◐ high · /effort"])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high")).isEmpty)
            let pane = "=\(session.name):"
            #expect(h.tmux.calls == [
                ["capture-pane", "-p", "-t", pane], ["send-keys", "-t", pane, "-l", "--", "/effort"],
                ["send-keys", "-t", pane, "Enter"], ["capture-pane", "-p", "-t", pane], ["send-keys", "-t", pane, "Right"],
                ["send-keys", "-t", pane, "-l", "--", "s"], ["capture-pane", "-p", "-t", pane],
            ])
            #expect(try h.launch()?.effort == "high")
        }
    }

    @Test(arguments: [
        ["◐ medium · /effort", "still the prompt ◐ medium · /effort"],
        ["◐ max · /effort", "Effort slider", "◐ max · /effort"],
    ])
    func aSliderThatDoesNotAnswerFallsBackToARestart(_ screens: [String]) async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, model: "opus"))
            h.tmux.screens(session.name, screens)
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "low")).isEmpty)
            let pane = "=\(session.name):"
            #expect(h.tmux.calls.contains(["send-keys", "-t", pane, "Escape"]))
            let respawn = try #require(h.tmux.calls.first { $0.first == "respawn-pane" })
            let settings = h.paths.settingsDir.appendingPathComponent(session.id + ".json").path
            #expect(Array(respawn.suffix(11)) == [
                Fake.claude, "--resume", Fake.claudeId, "--settings", settings, "--permission-mode", "default",
                "--model", "opus", "--effort", "low",
            ])
        }
    }

    /// Claude Code 2.1.332 shows no effort footer once a turn ran: the start level is read
    /// from the open slider, success from its "Set effort level to …" line (W4-LIVE B2).
    @Test func withoutTheFooterTheSliderItselfGivesTheLevel() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId))
            h.tmux.screens(session.name, [
                "❯ \n  ⏸ manual mode on", ClaudeEffortSliderTests.slider(marker: 30),
                "  ⎿  Set effort level to medium (this session only): Balanced\n❯ \n  ⏸ manual mode on",
            ])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "medium")).isEmpty)
            let pane = "=\(session.name):"
            #expect(h.tmux.calls == [
                ["capture-pane", "-p", "-t", pane], ["send-keys", "-t", pane, "-l", "--", "/effort"],
                ["send-keys", "-t", pane, "Enter"], ["capture-pane", "-p", "-t", pane],
                ["send-keys", "-t", pane, "Left"], ["send-keys", "-t", pane, "Left"],
                ["send-keys", "-t", pane, "-l", "--", "s"], ["capture-pane", "-p", "-t", pane],
            ])
            #expect(try h.launch()?.effort == "medium")
        }
    }

    @Test func aSliderAlreadyAtTheLevelIsClosedWithoutChangingIt() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId))
            h.tmux.screens(session.name, ["❯ \n  ⏸ manual mode on", ClaudeEffortSliderTests.slider(marker: 20)])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high")).isEmpty)
            let pane = "=\(session.name):"
            #expect(Array(h.tmux.calls.suffix(2)) == [["capture-pane", "-p", "-t", pane], ["send-keys", "-t", pane, "Escape"]])
            #expect(!h.tmux.calls.contains { $0.first == "respawn-pane" })
            #expect(try h.launch()?.effort == "high")
        }
    }

    @Test func aSliderWhoseLevelCannotBeReadFallsBackToARestart() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId))
            h.tmux.screens(session.name, ["❯ \n  ⏸ manual mode on", "Effort\n  s to use this session only", "❯ \n  ⏸ manual mode on"])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high")).isEmpty)
            #expect(h.tmux.calls.contains(["send-keys", "-t", "=\(session.name):", "Escape"]))
            #expect(h.tmux.calls.contains { $0.first == "respawn-pane" })
        }
    }

    @Test func aSliderLevelAlreadySetOrUltracodeNeedsNoKeys() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession()
            h.tmux.screens(session.name, ["◐ high · /effort"])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high")).isEmpty)
            #expect(h.tmux.calls == [["capture-pane", "-p", "-t", "=\(session.name):"]])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "ultracode")).isEmpty)
            #expect(h.tmux.calls.last { $0.first == "respawn-pane" }?.suffix(2) == ["--effort", "ultracode"])
        }
    }

    @Test func aNewClaudeModelRestartsWithIt() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, effort: "max"))
            h.tmux.setDead(false)
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: "claude-opus-5-5", effort: nil)).isEmpty)
            let pane = "=\(session.name):"
            #expect(Array(h.tmux.calls.prefix(4)) == [["set-option", "-w", "-t", pane, "remain-on-exit", "on"]] + typed(session.name, "/exit"))
            #expect(h.tmux.calls.filter { $0.first == "display-message" }.count == 3)
            let respawn = try #require(h.tmux.calls.first { $0.first == "respawn-pane" })
            // The restarted Claude gets its plan tools again, as at the first start.
            #expect(Array(respawn.prefix(11)) == [
                "respawn-pane", "-k", "-t", pane, "-c", h.projectPath, "-e", "CLAUDE_CODE_ENABLE_TODO_TOOLS=1",
                "-e", "MC_HOOK_SOCKET=\(h.paths.hookSocket.path)", "-e",
            ])
            #expect(respawn.suffix(4) == ["--model", "claude-opus-5-5", "--effort", "max"])
            #expect(h.tmux.calls.last == ["set-option", "-w", "-t", pane, "remain-on-exit", "off"])
            #expect(try h.launch()?.model == "claude-opus-5-5")
        }
    }

    @Test func aClaudeSessionWithoutConversationCannotRestart() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId))
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: "opus", effort: nil))
                == [.error("this session cannot be restarted")])
        }
    }

    @Test func aTmuxFailureIsReported() async throws {
        try await withLifecycle { h in
            try await h.addSession()
            h.tmux.failing("set-option")
            #expect(await h.engine.handle(.setSessionModel(sessionId: Fake.claudeId, model: "opus", effort: nil))
                == [.error("tmux failed")])
            #expect(h.tmux.calls.count == 1)
            h.tmux.failing("respawn-pane")
        }
    }

    @Test func theRespawnRefusesBadInput() async throws {
        let tmux = TmuxController(runner: FakeTmux(), tmux: URL(fileURLWithPath: "/t"), server: "mc-fake")
        await #expect(throws: TmuxError.emptyCommand) {
            try await tmux.respawn(name: "n", cwd: URL(fileURLWithPath: "/"), env: [:], command: [])
        }
        await #expect(throws: TmuxError.invalidEnvironmentKey("1X")) {
            try await tmux.respawn(name: "n", cwd: URL(fileURLWithPath: "/"), env: ["1X": "y"], command: ["a"])
        }
        await #expect(throws: TmuxError.invalidSessionName("a:b")) { try await tmux.paneIsDead(name: "a:b") }
        await #expect(throws: TmuxError.invalidSessionName("a.b")) { try await tmux.setRemainOnExit(name: "a.b", true) }
        await #expect(throws: TmuxError.invalidSessionName("-x")) {
            try await tmux.respawn(name: "-x", cwd: URL(fileURLWithPath: "/"), env: [:], command: ["a"])
        }
        #expect(try await tmux.capture(name: "n", lines: 5, joined: true) == FakeTmux.idle)
    }
}

@Suite struct LifecycleRestartTests {
    @Test func claudeRestartsInPlaceAndRecordsTheVersion() async throws {
        try await withLifecycle { h in
            _ = await h.engine.handle(.listAgents)
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, launchedVersion: "2.1.300"))
            let recorder = await h.subscribe()
            await h.engine.announceLifecycle(of: [session.id, "gone"])
            #expect(await recorder.waitForMessage { $0.lifecycle?.restartAvailable == true })
            #expect(await h.engine.handle(.restartSession(sessionId: session.id)).isEmpty)
            #expect(h.tmux.calls == typed(session.name, "/restart"))
            #expect(try h.launch()?.launchedVersion == "2.1.332")
            #expect(await recorder.waitForMessage { $0.lifecycle?.restartAvailable == false && $0.lifecycle?.busy == false })
        }
    }

    @Test func codexRestartsThroughResumeWithEveryFlag() async throws {
        try await withLifecycle { h in
            _ = await h.engine.handle(.listAgents)
            let session = try await h.addSession(id: "c", agent: .codex, launch: SessionLaunch(
                sessionId: "c", conversationId: Fake.codexThread, model: "gpt-6.2-sol", effort: "high"))
            #expect(await h.engine.handle(.restartSession(sessionId: "c")).isEmpty)
            let pane = "=\(session.name):"
            #expect(Array(h.tmux.calls[1...3]) == typed(session.name, "/quit"))
            #expect(h.tmux.calls[0] == ["set-option", "-w", "-t", pane, "remain-on-exit", "on"])
            let respawn = try #require(h.tmux.calls.first { $0.first == "respawn-pane" })
            let command = Array(respawn.drop { $0 != "--" }.dropFirst())
            #expect(command == [
                h.codex, "resume", Fake.codexThread, "--cd", h.projectPath, "--sandbox", "workspace-write", "-c", "hooks.Stop=[]",
                "-m", "gpt-6.2-sol", "-c", #"model_reasoning_effort="high""#, "-c", "check_for_update_on_startup=false",
            ])
            #expect(respawn.contains("MC_SESSION_ID=c"))
            #expect(try h.launch("c")?.launchedVersion == "0.172.0")
        }
    }

    @Test func codexRestartNeedsItsThreadTheCLIAndALauncher() async throws {
        try await withLifecycle(codexLaunch: { _ in nil }) { h in
            try await h.addSession(id: "a", agent: .codex, launch: SessionLaunch(sessionId: "a"))
            #expect(await h.engine.handle(.restartSession(sessionId: "a")) == [.error("this session cannot be restarted")])
            try await h.addSession(id: "b", agent: .codex, launch: SessionLaunch(sessionId: "b", conversationId: Fake.codexThread))
            #expect(await h.engine.handle(.restartSession(sessionId: "b")) == [.error("Codex is not installed")])
            _ = await h.engine.handle(.listAgents)
            #expect(await h.engine.handle(.restartSession(sessionId: "b"))
                == [.error("Codex sessions are not available on this host")])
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
