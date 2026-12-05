import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Model, effort, restart and update over the drivers, and the Codex version gate.
@Suite(.timeLimit(.minutes(1))) struct LifecycleDriveTests {
    private func start(_ h: LifecycleHarness, agent: AgentKind = .claude, prompt: String? = nil) async throws -> String {
        let before = Set(try h.store.sessions().map(\.id))
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: prompt, agent: agent)).isStarted)
        return try #require(try h.store.sessions().first { !before.contains($0.id) }?.id)
    }

    // MARK: Model and effort

    @Test func aModelOrEffortReachesTheLiveAgentAtOnceEvenMidTurn() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h, prompt: "fix the bug")
            #expect(try h.store.sessions().first?.status == .working)
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "sonnet", effort: "high")).isEmpty)
            #expect(drivers.last?.calls.applied == [.model("sonnet"), .effort("high")])
            #expect(try h.launch(id) == SessionLaunch(
                sessionId: id, conversationId: id, model: "sonnet", effort: "high", launchedVersion: "2.1.332"))
            #expect(await recorder.waitForMessage { $0.lifecycleState?.model == "sonnet" && $0.lifecycleState?.effort == "high" })
            // An effort alone keeps the model.
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: nil, effort: "low")).isEmpty)
            #expect(try h.launch(id)?.model == "sonnet")
            #expect(drivers.launched.count == 1)
        }
    }

    @Test func aSessionWithoutAnAgentOnlyStoresTheChoiceForItsNextLaunch() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h)
            await h.engine.stopAgent(of: id)
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: nil)).isEmpty)
            #expect(drivers.launched.first?.calls.applied.isEmpty == true)
            _ = await h.engine.handle(.sendText(sessionId: id, text: "go on"))
            #expect(h.recorder.specs.last?.model == "opus")
        }
    }

    @Test func modelsComeFromTheSessionsCatalogWhenItHasOne() async throws {
        let agent = ComposeAgent()
        let listed = AgentModelOption(id: "opus", label: "Opus", efforts: ["low", "high", "bad effort"], defaultEffort: "high")
        agent.greeting = [.catalog(SessionCatalog(
            sessionId: "x", commands: [], agents: [], models: [listed, listed, AgentModelOption(id: "-bad", label: "", efforts: [], defaultEffort: nil)],
            modes: [.rules], mcp: []))]
        let drivers = ComposeDrivers([agent])
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h)
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: "high")).isEmpty)
            // The built-in list has Sonnet; this session's agent did not list it.
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "sonnet", effort: nil))
                == [.error("unknown model or effort")])
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: "bad effort"))
                == [.error("unknown model or effort")])
        }
    }

    @Test func aListedCatalogKeepsOnlySafeEntries() throws {
        #expect(ModelCatalog.listed([], agent: .claude) == nil)
        let codex = try #require(ModelCatalog.listed([AgentModelOption(id: "gpt-7", label: "", efforts: ["high"], defaultEffort: nil)], agent: .codex))
        #expect(!codex.acceptsClaudeIds && codex.efforts == ["high"])
        #expect(ModelCatalog.listed([AgentModelOption(id: "a b", label: "", efforts: [], defaultEffort: nil)], agent: .codex) == nil)
        let claude = try #require(ModelCatalog.listed([
            AgentModelOption(id: "opus", label: "Opus", efforts: ["low", "high"], defaultEffort: "-x"),
            AgentModelOption(id: "sonnet", label: "Sonnet", efforts: ["high", "max"], defaultEffort: "high"),
        ], agent: .claude))
        #expect(claude.efforts == ["low", "high", "max"])
        #expect(claude.models.first?.defaultEffort == nil)
        #expect(claude.acceptsClaudeIds)
        #expect(claude.validate(model: "claude-opus-5-5", effort: nil) == .success(LaunchChoice(model: "claude-opus-5-5")))
    }

    @Test func modelChangesAreRefusedWithFixedWords() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h)
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: nil, effort: nil)) == [.error("nothing to change")])
            #expect(await h.engine.handle(.setSessionModel(sessionId: "nope", model: "opus", effort: nil)) == [.error("unknown session")])
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "gpt-x", effort: nil)) == [.error("unknown model or effort")])
            // A model taken and an effort refused: the stored choice is what the agent runs.
            drivers.last?.applyFailures["effort"] = .refused("effort")
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "sonnet", effort: "high"))
                == [.error("The agent refused the request.")])
            #expect(try h.launch(id)?.model == "sonnet")
            #expect(try h.launch(id)?.effort == nil)
            drivers.last?.applyFailures["effort"] = nil
            drivers.last?.applyFailures["model"] = .timedOut("set_model")
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: nil))
                == [.error("The agent did not answer in time.")])
            #expect(try h.launch(id)?.model == "sonnet")
            try h.store.setDrive(.terminal, sessionId: id)
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: nil))
                == [.error("this conversation is open in a terminal")])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.setSessionModel(sessionId: id, model: "opus", effort: nil)) == [.error("store failure")])
        }
    }

    // MARK: Restart

    @Test func aRestartStopsTheAgentAndResumesItsConversation() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h, prompt: "fix the bug")
            try h.store.upsert(try #require(try h.store.sessions().first).with(status: .idle, lastActivity: h.clock.now))
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.restartSession(sessionId: id)).isEmpty)
            #expect(drivers.launched.first?.calls.stops == 1)
            #expect(h.recorder.specs.last?.conversation == .resume(id: id))
            #expect(await recorder.waitForMessage { $0.lifecycleState?.busy == true })
            #expect(await recorder.waitForMessage { $0.lifecycleState?.busy == false })
        }
    }

    @Test func aRestartIsRefusedMidTurnInATerminalOrWhenTheAgentCannotStart() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            let id = try await start(h, prompt: "fix the bug")
            #expect(await h.engine.handle(.restartSession(sessionId: id)) == [.error("session is busy")])
            #expect(await h.engine.handle(.restartSession(sessionId: "nope")) == [.error("unknown session")])
            try h.store.setDrive(.terminal, sessionId: id)
            #expect(await h.engine.handle(.restartSession(sessionId: id)) == [.error("this conversation is open in a terminal")])
            try h.store.setDrive(.structured, sessionId: id)
            try h.store.upsert(try #require(try h.store.sessions().first).with(status: .idle, lastActivity: h.clock.now))
            try h.store.setConversation("not-a-uuid", sessionId: id)
            #expect(await h.engine.handle(.restartSession(sessionId: id)) == [.error("The agent refused the request.")])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.restartSession(sessionId: id)) == [.error("store failure")])
        }
    }

    // MARK: Updates

    @Test func claudeRestartsItsOutdatedLiveSessionsBetweenTurns() async throws {
        let (old, busy) = (ComposeAgent(), ComposeAgent())
        old.version = "2.1.300"
        busy.version = "2.1.300"
        let drivers = ComposeDrivers([old, busy])
        try await withLifecycle(drivers: drivers.drivers) { h in
            _ = await h.engine.handle(.listAgents)
            let idle = try await start(h)
            _ = try await start(h, prompt: "keep working")
            let cold = try await start(h)
            await h.engine.stopAgent(of: cold)
            try h.store.setLaunchedVersion("2.1.300", sessionId: cold)
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.updateAgent(agent: .claude)).isEmpty)
            #expect(old.calls.stops == 1)
            #expect(busy.calls.stops == 0)
            #expect(h.recorder.specs.last?.conversation == .new(id: idle))
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .claude, phase: .succeeded,
                message: "Restarted 1 session(s) on 2.1.332; 1 session(s) that are not idle can restart once they are.") })
        }
    }

    @Test func codexUpdatesBetweenTurnsAndRestartsItsLiveSessions() async throws {
        let live = ComposeAgent()
        live.receipt = .injected
        let drivers = ComposeDrivers([live])
        try await withLifecycle(drivers: drivers.drivers) { h in
            _ = await h.engine.handle(.listAgents)
            let (hot, cold) = ("00000000-0000-4000-8000-0000000000c1", "00000000-0000-4000-8000-0000000000c2")
            try await h.addSession(id: hot, agent: .codex, launch: SessionLaunch(sessionId: hot))
            try await h.addSession(id: cold, agent: .codex, launch: SessionLaunch(sessionId: cold))
            _ = await h.engine.handle(.sendText(sessionId: hot, text: "hello there"))
            #expect(live.calls.inputs.count == 1)
            let recorder = await h.subscribe()
            h.updater.answer([h.codex, "update"], .ok("Update ran successfully! Please restart Codex."))
            h.cli.answer([h.codex, "--version"], .ok("codex-cli 0.172.4"))
            #expect(await h.engine.handle(.updateAgent(agent: .codex)).isEmpty)
            #expect(live.calls.stops == 1)
            #expect(drivers.launched.count == 2)
            #expect(h.recorder.specs.last?.executable.path == h.codex)
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .codex, phase: .succeeded, message: "Codex 0.172.4; restarted 1 running session(s).") })
        }
    }

    // MARK: The Codex version gate

    @Test func anUnsupportedCodexIsUnusableWithAReason() async throws {
        let drivers = ComposeDrivers()
        try await withLifecycle(drivers: drivers.drivers) { h in
            h.cli.answer([h.codex, "--version"], .ok("codex-cli 0.180.0\n"))
            guard case .agentInventory(let statuses) = await h.engine.handle(.listAgents).first else { return #expect(Bool(false)) }
            let codex = try #require(statuses.first { $0.agent == .codex })
            #expect(!codex.usable)
            #expect(codex.installed)
            #expect(codex.unusableReason == "Octopod supports Codex 0.172; this Mac has 0.180.0")
            #expect(statuses.first { $0.agent == .claude }?.unusableReason == nil)
            #expect(await h.engine.launchChoice(for: .codex, model: nil, effort: nil)
                == .failure(LifecycleFailure("Octopod supports Codex 0.172; this Mac has 0.180.0")))
            #expect(await h.engine.handle(.resumeConversation(projectPath: h.projectPath, agent: .codex, conversationId: Fake.codexThread))
                == [.error("unknown conversation")])
            #expect(drivers.launched.isEmpty)
            #expect(AgentInventory.unsupportedCodex(AgentVersion(0, 172, 9)) == nil)
        }
    }

    @Test func theInventoryTickNoLongerReadsScreens() async throws {
        try await withLifecycle { h in
            // A driven session has no screen to read.
            try h.store.setDrive(.structured, sessionId: try await h.addSession().id)
            await h.engine.lifecycleTick()
            #expect(await eventually { h.cli.calls.contains { $0.last == "--version" } })
            try await Task.sleep(for: .milliseconds(20))
            #expect(!h.tmux.calls.contains { $0.first == "capture-pane" })
        }
    }
}

private extension ServerMessage {
    var lifecycleState: SessionLifecycleState? {
        if case .sessionLifecycle(let state) = self { return state }
        return nil
    }
}
