import Foundation
import MCProtocol
import Testing
@testable import MCHost

// MARK: - Notifications and stops

@Suite struct HostEngineEventTests {
    @Test(arguments: ["agent_needs_input", "elicitation_dialog"])
    func attentionNotificationsWaitOnMe(_ type: String) async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            let reply = await h.engine.handleHook(h.event(.notification, payload: ["notification_type": .string(type)]))
            #expect(reply.verdict == nil)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.status == .waitingOnMe } })
            #expect(await eventually { h.poster.posted == ["demo needs you"] })
        }
    }

    @Test(arguments: [JSONValue.string("permission_prompt"), .string("auth_success"), .string("idle_prompt"), .number(1)])
    func otherNotificationsChangeNothing(_ type: JSONValue) async throws {
        try await withHarness { h in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.notification, payload: ["notification_type": type]))
            #expect(try h.session()?.status == .working)
            try await Task.sleep(for: .milliseconds(30))
            #expect(h.poster.posted.isEmpty)
        }
    }

    @Test func stopIdlesAndStopFailureErrors() async throws {
        try await withHarness { h in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.stop))
            #expect(try h.session()?.status == .idle)
            #expect(try h.session()?.lastActivity == h.clock.now)
            _ = await h.engine.handleHook(h.event(.stopFailure, payload: ["error": .string("rate_limit")]))
            #expect(try h.session()?.status == .errored)
        }
    }

    @Test func eventsForUnknownSessionsAreIgnored() async throws {
        try await withHarness { h in
            let recorder = await h.subscribe()
            _ = await h.engine.handleHook(h.event(.stop, session: "ghost"))
            try await Task.sleep(for: .milliseconds(30))
            #expect(recorder.events.allSatisfy { $0.isSnapshot })
        }
    }

    @Test func unchangedStatusEmitsNothing() async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            let recorder = await h.subscribe()
            _ = await h.engine.handleHook(h.event(.stop))
            try await Task.sleep(for: .milliseconds(30))
            #expect(recorder.events.allSatisfy { $0.isSnapshot })
        }
    }
}

// MARK: - Sessions

@Suite struct HostEngineSessionTests {
    @Test(arguments: ["/etc", "/tmp/../etc", "", "relative/demo"])
    func startSessionRefusesPathsOutsideTheScannedProjects(_ path: String) async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.startSession(projectPath: path, prompt: nil))
            #expect(replies == [.error("unknown project")])
            #expect(h.runner.calls.isEmpty)
            let check502 = try h.store.sessions().isEmpty
            #expect(check502)
        }
    }

    @Test func startSessionRefusesATraversalIntoAProject() async throws {
        try await withHarness { h in
            let sneaky = h.projectPath + "/../demo"
            #expect(await h.engine.handle(.startSession(projectPath: sneaky, prompt: nil)) == [.error("unknown project")])
        }
    }

    /// I1: a prompt can never become an option of the claude command line.
    @Test(arguments: [
        "--dangerously-skip-permissions", "-p", " --settings=x", "\n\t-x and more", "--permission-mode=bypassPermissions now",
        // N2: a combining mark makes "-\u{301}" one Character that does not equal "-".
        "-\u{301}-dangerously-skip-permissions now",
    ])
    func startSessionRefusesOptionLikePrompts(_ prompt: String) async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: prompt))
            #expect(replies == [.error("prompt must not start with '-'")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    /// I1: claude dispatches a lone subcommand name (`purge`, `update`) even after `--`.
    @Test(arguments: ["purge", "update", " doctor ", "install\n"])
    func startSessionRefusesSingleWordPrompts(_ prompt: String) async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: prompt))
            #expect(replies == [.error("prompt must be more than one word")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test(arguments: ["", "  \n "])
    func aBlankPromptIsNoPrompt(_ prompt: String) async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: prompt)).isEmpty)
            // The agent was started and got no message.
            let started = try #require(try h.store.sessions().first?.id)
            let agent = try #require(h.agents.agent(of: started))
            #expect(agent.calls.starts == 1 && agent.calls.sends.isEmpty)
            let task = try h.store.sessions().first?.task
            #expect(task == nil)
        }
    }

    @Test func startSessionCapsThePrompt() async throws {
        try await withHarness { h in
            let atCap = String(repeating: "p ", count: HostEngine.maxTextBytes / 2)
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: atCap)).isEmpty)
            let over = atCap + "p"
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: over)) == [.error("prompt too long")])
        }
    }

    @Test func listProjectsReturnsTheScan() async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.listProjects)
            #expect(replies == [.projects([ProjectInfo(name: "demo", path: h.projectPath)])])
        }
    }

    @Test func aMissingProjectSourceYieldsNoProjects() async throws {
        try await withHarness { h in
            try FileManager.default.removeItem(at: h.base.appendingPathComponent("projects"))
            #expect(await h.engine.handle(.listProjects) == [.projects([])])
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)) == [.error("unknown project")])
        }
    }

    @Test func supervisorIsNotServedYet() async throws {
        try await withHarness { h in
            let id = UUID()
            let messages: [ClientMessage] = [
                .openProject(projectPath: "/p"), .closeProject(projectPath: "/p"), .refreshProjectSummary(projectPath: "/p"),
                .requestIdeas(projectPath: "/p"), .acceptIdea(id: id), .dismissIdea(id: id, reason: nil),
                .sendThreadMessage(projectPath: "/p", text: "x", ideaId: nil),
                .openSupervisor, .closeSupervisor, .sendSupervisorMessage(text: "x", context: nil),
            ]
            for message in messages {
                #expect(await h.engine.handle(message) == [.error("supervisor not available")])
            }
        }
    }

    @Test func noTimelineServiceMeansNoTimeline() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil)) == [.error("timeline not available")])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "s-1")) == [.error("timeline not available")])
        }
    }

    @Test func sendTextAndInterruptReachTmux() async throws {
        try await withHarness { h in
            let session = try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "hello")).isEmpty)
            #expect(await h.engine.handle(.interrupt(sessionId: "s-1")).isEmpty)
            #expect(h.runner.calls == [
                ["send-keys", "-t", "=\(session.name):", "-l", "--", "hello"],
                ["send-keys", "-t", "=\(session.name):", "Enter"],
                ["send-keys", "-t", "=\(session.name):", "Escape"],
            ])
        }
    }

    /// F9: text sent to a session sets it working again.
    @Test(arguments: [SessionStatus.idle, .waitingOnMe, .errored])
    func sendTextSetsTheSessionWorking(_ status: SessionStatus) async throws {
        try await withHarness { h in
            try h.addSession(status: status)
            let recorder = await h.subscribe()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "go on")).isEmpty)
            #expect(try h.session()?.status == .working)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.status == .working } })
        }
    }

    @Test func failedSendTextLeavesTheStatus() async throws {
        try await withHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data()) }) { h in
            try h.addSession(status: .idle)
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "t")) == [.error("tmux failed")])
            #expect(try h.session()?.status == .idle)
        }
    }

    @Test func sessionCommandsNeedAKnownSession() async throws {
        try await withHarness { h in
            for message in [ClientMessage.sendText(sessionId: "x", text: "t"), .interrupt(sessionId: "x"), .retire(sessionId: "x")] {
                #expect(await h.engine.handle(message) == [.error("unknown session")])
            }
            #expect(h.runner.calls.isEmpty)
        }
    }

    /// N1: NUL and other control characters never reach a process argument.
    @Test(arguments: ["purge\u{0000} now", "fix\u{1B}[31m it", "a\u{85}b c", "a\u{9F} b", "fix the\r\nbug", "a\u{7F} b"])
    func startSessionRefusesControlCharacters(_ prompt: String) async throws {
        try await withHarness { h in
            let replies = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: prompt))
            #expect(replies == [.error("invalid characters")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func promptsMayContainNewlinesAndTabs() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: "fix\nthe\tbug")).isEmpty)
            let started = try #require(try h.store.sessions().first?.id)
            let agent = try #require(h.agents.agent(of: started))
            #expect(agent.calls.sends == ["fix\nthe\tbug"])
        }
    }

    @Test(arguments: ["hi\u{0000}", "\u{1B}[2J", "x\u{90}y"])
    func sendTextRefusesControlCharacters(_ text: String) async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: text)) == [.error("invalid characters")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func sendTextAllowsNewlinesAndTabs() async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "a\nb\tc")).isEmpty)
        }
    }

    @Test func sendTextIsCapped() async throws {
        try await withHarness { h in
            try h.addSession()
            let over = String(repeating: "t", count: HostEngine.maxTextBytes + 1)
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: over)) == [.error("text too long")])
            #expect(h.runner.calls.isEmpty)
        }
    }

    @Test func tmuxFailuresAreReported() async throws {
        try await withHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data()) }) { h in
            try h.addSession()
            #expect(await h.engine.handle(.sendText(sessionId: "s-1", text: "t")) == [.error("tmux failed")])
            #expect(await h.engine.handle(.interrupt(sessionId: "s-1")) == [.error("tmux failed")])
        }
    }

    @Test func retireSucceedsWhenTmuxNoLongerHasTheSession() async throws {
        try await withHarness(respond: { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data("can't find session".utf8)) }) { h in
            try h.addSession()
            #expect(await h.engine.handle(.retire(sessionId: "s-1")).isEmpty)
            #expect(try h.store.sessions().isEmpty)
        }
    }

    @Test func helloThroughHandleSendsNothing() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.hello(cursor: 3)).isEmpty)
        }
    }

}

