import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A pane whose screen the test sets, and which redraws as the real TUI does when a key
/// arrives: `onKey` maps a key to the next screen.
private final class Pane: Sendable {
    private let state: Mutex<(screen: String, onKey: [String: String])>

    init(_ screen: String, onKey: [String: String] = [:]) {
        state = Mutex((screen, onKey))
    }

    func show(_ text: String, onKey: [String: String] = [:]) {
        state.withLock { $0 = (text, onKey) }
    }

    var respond: @Sendable ([String]) -> ProcessResult {
        { [self] args in
            state.withLock { state in
                if args.first == "capture-pane" { return FakeProcessRunner.ok(state.screen) }
                if args.first == "send-keys", let next = state.onKey[args.last ?? ""] { state.screen = next }
                return FakeProcessRunner.ok()
            }
        }
    }
}

/// Holds one read of the screen, once taken, until `release`, so a hook can arrive while a
/// look is under way. The read blocks its own thread, not the engine.
private final class ScreenGate: Sendable {
    private let state = Mutex((armed: false, holding: false))
    private let released = DispatchSemaphore(value: 0)

    var holding: Bool { state.withLock { $0.holding } }

    func arm() { state.withLock { $0.armed = true } }

    func release() { released.signal() }

    func pass(_ args: [String]) {
        guard args.first == "capture-pane" else { return }
        let holds = state.withLock { state in
            defer { state.armed = false }
            state.holding = state.armed
            return state.armed
        }
        if holds { _ = released.wait(timeout: .now() + 30) }
    }
}

private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

private func keys(_ h: EngineHarness) -> [String] {
    h.runner.calls.filter { $0.first == "send-keys" }.compactMap(\.last)
}

private func captures(_ h: EngineHarness) -> Int {
    h.runner.calls.filter { $0.first == "capture-pane" }.count
}

private let trustNo = DialogScreens.trust(selectingYes: false)
private let trustYes = DialogScreens.trust(selectingYes: true)
private let codexTrust = "Folder access\n\n  Trust this folder?\n  Your trust decision will be saved.\n› 1. Trust and continue\n  2. Back to Agent Command Center\n"
private let codexHooks = "Hooks need review\n  19 hooks are new or changed\n› 1. Review\n  2. Trust all and continue\n  3. Continue without trusting\n"

/// R1 H4-1 and V1 M5: an agent's trust question is the user's to answer. The host shows
/// it as a card and presses a key only on the user's click (Claude), or never (Codex).
@Suite struct HostEngineTrustTests {
    private static let watching = DialogTiming(pollInterval: .milliseconds(2), launchPolls: 20, stallAfter: 10)

    /// Starts a Claude session whose pane shows `pane`, and returns it once the host has
    /// seen its trust question.
    private func startAsking(_ h: EngineHarness, mode: PermissionMode = .rules) async throws -> SessionInfo {
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: mode)).isEmpty)
        let session = try #require(try h.store.sessions().first)
        #expect(await eventually { await h.engine.dialogState.trust[session.id] == .folder })
        return session
    }

    @Test func theQuestionReachesClientsAndNoKeyIsPressed() async throws {
        let h = try EngineHarness(respond: Pane(trustNo).respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        let session = try await startAsking(h)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.trustPrompt == .folder } })
        // The terminal can always answer it: a client that predates the card is told to look there.
        #expect(recorder.events.compactMap(\.updatedSession).last { $0.trustPrompt == .folder }?.needsTerminal == true)
        // A client that connects later sees it in its snapshot.
        let late = await h.subscribe()
        #expect(await late.waitFor { events in
            events.contains { if case .snapshot(let sessions, _, _, _) = $0 { sessions.first?.trustPrompt == .folder } else { false } }
        })
        #expect(await eventually { captures(h) >= Self.watching.launchPolls })
        // Announced once, however often the host looks.
        #expect(recorder.events.filter { $0.updatedSession?.trustPrompt == .folder }.count == 1)
        #expect(keys(h).isEmpty)
        // Text sent meanwhile is refused: its Enter (or a digit) would pick an option.
        for text in ["", "1", "yes"] {
            #expect(await h.engine.handle(.sendText(sessionId: session.id, text: text)) == [.error(HostEngine.trustFirstReason)])
        }
        #expect(keys(h).isEmpty)
    }

    @Test func theUsersYesIsPressedOnTheirClickAndTheLaunchGoesOn() async throws {
        let pane = Pane(trustNo, onKey: ["Down": trustYes, "Enter": DialogScreens.chrome, "Escape": DialogScreens.prompt])
        let log = LogLines()
        let h = try EngineHarness(respond: pane.respond, log: log.append, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        let session = try await startAsking(h)
        #expect(keys(h).isEmpty)
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true)).isEmpty)
        #expect(Array(keys(h).prefix(2)) == ["Down", "Enter"])
        #expect(log.all.contains("host: the user trusted the folder of session \(session.id)"))
        #expect(await recorder.waitFor { $0.last { $0.updatedSession != nil }?.updatedSession?.trustPrompt == nil })
        #expect(await h.engine.dialogState.trust.isEmpty)
        // Claude goes on starting: its next launch dialog is the host's to answer again.
        #expect(await eventually { keys(h) == ["Down", "Enter", "Escape"] })
        // A second click has nothing to answer.
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true))
            == [.error(HostEngine.noTrustQuestionReason)])
    }

    @Test func theUsersNoExitsWithoutTrusting() async throws {
        let pane = Pane(trustNo, onKey: ["Enter": "[exited]\n"])
        let log = LogLines()
        let h = try EngineHarness(respond: pane.respond, log: log.append, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let session = try await startAsking(h)
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: false)).isEmpty)
        #expect(keys(h) == ["Enter"])
        #expect(log.all.contains("host: the user declined the folder of session \(session.id)"))
    }

    @Test func aClickIsOnlyHonouredForAQuestionStillOnScreen() async throws {
        let pane = Pane(trustNo)
        let h = try EngineHarness(respond: pane.respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: "nope", trust: true)) == [.error("unknown session")])
        let session = try await startAsking(h)
        // (Once the launch watch is over, nothing but this test changes what is shown.)
        #expect(await eventually { captures(h) >= Self.watching.launchPolls })
        // Answered in the terminal meanwhile, or another dialog took its place: no key.
        for screen in [DialogScreens.prompt, DialogScreens.permission] {
            await h.engine.setTrustPrompt(.folder, for: session.id)
            pane.show(screen)
            #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true))
                == [.error(HostEngine.trustQuestionGoneReason)])
            #expect(await h.engine.dialogState.trust.isEmpty)
        }
        #expect(keys(h).isEmpty)
        try h.store.rawDatabase.execute("DROP TABLE sessions")
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true)) == [.error("store failure")])
    }

    @Test func aPaneThatCannotBeReadOrTypedIntoIsReported() async throws {
        let log = LogLines()
        let failing = Mutex(false)
        let pane = Pane(trustNo)
        let h = try EngineHarness(
            respond: { args in failing.withLock { $0 } ? FakeProcessRunner.failure(1, "no pane") : pane.respond(args) },
            log: log.append, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let session = try await startAsking(h)
        failing.withLock { $0 = true }
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true)) == [.error("tmux failed")])
        #expect(log.all.contains("host: could not answer the trust question of session \(session.id)"))
        // Still asking: the user can try again.
        #expect(await h.engine.dialogState.trust[session.id] == .folder)
    }

    @Test func answeringInTheTerminalClearsTheCard() async throws {
        let pane = Pane(trustNo)
        let h = try EngineHarness(respond: pane.respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        let session = try await startAsking(h)
        // The user said yes in the terminal: Claude's first hook arrives.
        pane.show(DialogScreens.prompt)
        _ = await h.engine.handleHook(h.event(.sessionStart, session: session.id))
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await recorder.waitFor { $0.last { $0.updatedSession != nil }?.updatedSession?.trustPrompt == nil })
        #expect(await h.engine.handle(.sendText(sessionId: session.id, text: "hello")).isEmpty)
    }

    @Test func aStalledSessionOnTheQuestionShowsTheCardAgain() async throws {
        let pane = Pane(trustNo)
        let h = try EngineHarness(respond: pane.respond)
        defer { h.cleanup() }
        try h.addSession()
        h.clock.advance(by: 60)
        // As after a host restart: nothing remembered, the stall check finds it.
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust == ["s-1": .folder])
        #expect(await h.engine.needsTerminal.isEmpty)
        #expect(keys(h).isEmpty)
        // Gone again (answered in the terminal, Claude now works): cleared.
        pane.show(DialogScreens.working)
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust.isEmpty)
        // Something else nobody recognises: no trust card, the terminal flag instead.
        await h.engine.setTrustPrompt(.folder, for: "s-1")
        pane.show("Some new prompt\n❯ Maybe\n")
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await h.engine.needsTerminal == ["s-1"])
        await h.engine.apply(.awaitsUser("some-future-dialog"), to: "s-1", stalled: false)
        #expect(await h.engine.dialogState.trust.isEmpty)
    }

    /// A look that read the question before the first hook came does not raise it again:
    /// the hook is newer than the screen it read.
    @Test func aLookOlderThanTheLatestHookChangesNothing() async throws {
        let pane = Pane(trustNo)
        let gate = ScreenGate()
        let h = try EngineHarness(respond: { args in
            let result = pane.respond(args)
            gate.pass(args)
            return result
        })
        defer { h.cleanup() }
        try h.addSession()
        h.clock.advance(by: 60)
        gate.arm()
        let look = Task { await h.engine.checkStalledSessions() }
        #expect(await eventually { gate.holding })
        // While the screen is read, the user answers in the terminal and Claude's hook arrives.
        pane.show(DialogScreens.prompt)
        _ = await h.engine.handleHook(h.event(.sessionStart, session: "s-1"))
        gate.release()
        await look.value
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await h.engine.needsTerminal.isEmpty)
        // The next look reads the screen as it is now.
        h.clock.advance(by: 60)
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust.isEmpty)
    }

    @Test func retiringForgetsTheQuestion() async throws {
        let h = try EngineHarness(respond: Pane(trustNo).respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        let session = try await startAsking(h)
        _ = await h.engine.handleHook(h.event(.preToolUse, session: session.id))
        await h.engine.setTrustPrompt(.folder, for: session.id)
        #expect(await h.engine.dialogState.ran == [session.id])
        #expect(await h.engine.handle(.retire(sessionId: session.id)).isEmpty)
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await h.engine.dialogState.ran.isEmpty)
    }

    @Test func aQuestionThatCannotBeAnnouncedIsNotKept() async throws {
        let log = LogLines()
        let h = try EngineHarness(log: log.append)
        defer { h.cleanup() }
        try h.addSession()
        // A session that is gone gets none.
        await h.engine.setTrustPrompt(.folder, for: "ghost")
        #expect(await h.engine.dialogState.trust.isEmpty)
        try h.breakTable("events")
        await h.engine.setTrustPrompt(.folder, for: "s-1")
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(log.all.contains { $0.hasPrefix("host: announcing the trust question of session s-1 failed") })
    }

    // MARK: Launch dialogs: only while launching, bypass only in bypass sessions

    @Test func theBypassConfirmationIsAcceptedOnlyForASessionStartedInBypassMode() async throws {
        let dialog = DialogScreens.bypass(selectingYes: false)
        let accepted = DialogScreens.bypass(selectingYes: true)
        let bypass = try EngineHarness(
            respond: Pane(dialog, onKey: ["Down": accepted, "Enter": DialogScreens.prompt]).respond, dialogTiming: Self.watching)
        defer { bypass.cleanup() }
        #expect(await bypass.engine.handle(.startSession(projectPath: bypass.projectPath, prompt: nil, permissionMode: .bypass)).isEmpty)
        #expect(await eventually { keys(bypass) == ["Down", "Enter"] })

        // The user asked for rules mode, yet the dialog shows (their own Claude settings):
        // nobody accepts it for them.
        for mode in [PermissionMode.rules, .acceptEdits] {
            let h = try EngineHarness(respond: Pane(dialog, onKey: ["Down": accepted]).respond, dialogTiming: Self.watching)
            defer { h.cleanup() }
            #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: mode)).isEmpty)
            #expect(await eventually { captures(h) == Self.watching.launchPolls })
            #expect(keys(h).isEmpty)
        }
    }

    /// R1 H4-2: once the session's agent has run, whatever looks like a dialog on its pane
    /// may be its own output. Nothing is answered any more.
    @Test func afterTheAgentHasRunNoLaunchDialogIsAnswered() async throws {
        // The launch watcher must outlive the test, which needs six more looks after its
        // setup: 200 looks (2 s) ran out on a busy machine. The test ends it below.
        let slow = DialogTiming(pollInterval: .milliseconds(10), launchPolls: 3_000, stallAfter: 10)
        let pane = Pane("Loading…\n")
        let h = try EngineHarness(respond: pane.respond, dialogTiming: slow)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: "do the thing", permissionMode: .bypass)).isEmpty)
        let session = try #require(try h.store.sessions().first)
        // Its start and its status line are not a turn.
        _ = await h.engine.handleHook(h.event(.sessionStart, session: session.id))
        _ = await h.engine.handleHook(h.event(.statusLine, session: session.id))
        #expect(await h.engine.dialogState.ran.isEmpty)
        // A tool ran: from here on the pane shows what the agent prints.
        _ = await h.engine.handleHook(h.event(.preToolUse, session: session.id))
        #expect(await h.engine.dialogState.ran == [session.id])
        let before = captures(h)
        for forged in [DialogScreens.chrome, DialogScreens.bypass(selectingYes: true), DialogScreens.resume(selected: "Resume")] {
            pane.show(forged)
            let seen = captures(h)
            #expect(await eventually { captures(h) >= seen + 2 })
        }
        #expect(captures(h) > before)
        #expect(keys(h).isEmpty)
        // A forgotten session is looked at no more: the watcher ends with the test.
        try h.store.removeSession(id: session.id)
    }

    /// R1 H4-2: a look that began before the agent's first tool ran answers nothing: what
    /// it may answer is decided once the screen is read, not when the look began.
    @Test func aLookUnderWayWhenTheAgentRunsAnswersNothing() async throws {
        let pane = Pane(DialogScreens.chrome, onKey: ["Escape": DialogScreens.prompt])
        let gate = ScreenGate()
        let h = try EngineHarness(respond: { args in
            let result = pane.respond(args)
            gate.pass(args)
            return result
        })
        defer { h.cleanup() }
        let session = try h.addSession()
        gate.arm()
        let look = Task { await h.engine.lookAtLaunch(of: session) }
        #expect(await eventually { gate.holding })
        _ = await h.engine.handleHook(h.event(.preToolUse, session: session.id))
        gate.release()
        await look.value
        #expect(keys(h).isEmpty)
        // Before the agent runs, the same look answers.
        let starting = try h.addSession(id: "s-2")
        await h.engine.lookAtLaunch(of: starting)
        #expect(keys(h) == ["Escape"])
    }

    /// R1 H4-2: retiring forgets that a session's agent ran. A look under way when its
    /// session is retired must not take that for a session still starting.
    @Test func aLookUnderWayWhenTheSessionIsRetiredAnswersNothing() async throws {
        let pane = Pane(DialogScreens.chrome, onKey: ["Escape": DialogScreens.prompt])
        let gate = ScreenGate()
        let h = try EngineHarness(respond: { args in
            let result = pane.respond(args)
            gate.pass(args)
            return result
        })
        defer { h.cleanup() }
        let session = try h.addSession()
        _ = await h.engine.handleHook(h.event(.preToolUse, session: session.id))
        gate.arm()
        let look = Task { await h.engine.lookAtLaunch(of: session) }
        #expect(await eventually { gate.holding })
        #expect(await h.engine.handle(.retire(sessionId: session.id)).isEmpty)
        gate.release()
        await look.value
        #expect(keys(h).isEmpty)
    }

    /// A dialog the host answered is logged even when a hook came during the look.
    @Test func anAnswerDuringAHookIsStillLogged() async throws {
        let log = LogLines()
        let pane = Pane(DialogScreens.chrome, onKey: ["Escape": DialogScreens.prompt])
        let gate = ScreenGate()
        let h = try EngineHarness(respond: { args in
            let result = pane.respond(args)
            gate.pass(args)
            return result
        }, log: log.append)
        defer { h.cleanup() }
        let session = try h.addSession()
        gate.arm()
        let look = Task { await h.engine.lookAtLaunch(of: session) }
        #expect(await eventually { gate.holding })
        // Its start is not a turn: the dialog may still be answered.
        _ = await h.engine.handleHook(h.event(.sessionStart, session: session.id))
        gate.release()
        await look.value
        #expect(keys(h) == ["Escape"])
        #expect(log.all.contains("host: answered the chrome-extension dialog of session \(session.id)"))
    }

    @Test func beforeTheAgentRunsALaunchDialogIsStillAnswered() async throws {
        let pane = Pane(DialogScreens.chrome, onKey: ["Escape": DialogScreens.prompt])
        let h = try EngineHarness(respond: pane.respond, dialogTiming: Self.watching)
        defer { h.cleanup() }
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil)).isEmpty)
        #expect(await eventually { keys(h) == ["Escape"] })
    }

    // MARK: Codex (V1 M5)

    @Test func aCodexTrustOrHookReviewDialogBecomesACardAndIsNeverTypedInto() async throws {
        let pane = Pane(codexTrust)
        // Watched long enough for the test to change the screen under it, on a busy machine too.
        let patient = DialogTiming(pollInterval: .milliseconds(5), launchPolls: 2_000, stallAfter: 10)
        let h = try EngineHarness(respond: pane.respond, dialogTiming: patient, codexPath: "/opt/homebrew/bin/codex")
        defer { h.cleanup() }
        let recorder = await h.subscribe()
        #expect(await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, agent: .codex)).isEmpty)
        let session = try #require(try h.store.sessions().first)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.trustPrompt == .folder && $0.updatedSession?.needsTerminal == true } })
        // The card cannot answer it: the user does, in the terminal.
        #expect(await h.engine.handle(.answerTrustPrompt(sessionId: session.id, trust: true))
            == [.error(HostEngine.noTrustQuestionReason)])
        #expect(await h.engine.handle(.sendText(sessionId: session.id, text: "")) == [.error(HostEngine.needsTerminalReason)])
        // The user trusted the folder there; Codex now asks about hooks.
        pane.show(codexHooks)
        #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.trustPrompt == .hooks } })
        // Both answered: the first hook arrives, and the card and the flag go.
        pane.show("› Ask Codex to do anything\n")
        _ = await h.engine.handleHook(h.event(.sessionStart, session: session.id))
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await h.engine.needsTerminal(sessionId: session.id) == false)
        #expect(captures(h) > 0)
        #expect(!h.runner.calls.contains { ["send-keys", "paste-buffer", "load-buffer"].contains($0.first ?? "") })
    }

    @Test func aCodexDialogIsFoundAgainAfterTheHostRestartsAndClearedWhenAnswered() async throws {
        let pane = Pane(codexHooks)
        let h = try EngineHarness(respond: pane.respond, codexPath: "/opt/homebrew/bin/codex")
        defer { h.cleanup() }
        try h.store.upsert(SessionInfo(
            id: "c-1", name: "demo-c1", projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .codex))
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust == ["c-1": .hooks])
        // Answered in the terminal, no hook yet: the card goes, the terminal flag stays.
        pane.show("› Ask Codex to do anything\n")
        await h.engine.checkStalledSessions()
        #expect(await h.engine.dialogState.trust.isEmpty)
        #expect(await h.engine.needsTerminal(sessionId: "c-1"))
        // After its first hook the pane is no longer read at all.
        _ = await h.engine.handleHook(h.event(.stop, session: "c-1"))
        let before = h.runner.calls.count
        await h.engine.checkStalledSessions()
        await h.engine.lookAtLaunch(of: try #require(try h.session("c-1")))
        #expect(h.runner.calls.count == before)
        #expect(!h.runner.calls.contains { $0.first == "send-keys" })
        #expect(TrustPrompt(CodexDialog.folderTrust) == .folder && TrustPrompt(CodexDialog.hookReview) == .hooks)
    }

    /// The hook lands while the host is reading the pane: the dialog it read is history.
    @Test func aHookThatArrivesDuringTheLookWins() async throws {
        let reading = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let h = try EngineHarness(
            respond: { args in
                if args.first == "capture-pane" {
                    reading.withLock { $0 = true }
                    release.wait()
                }
                return FakeProcessRunner.ok(codexTrust)
            },
            codexPath: "/opt/homebrew/bin/codex")
        defer { h.cleanup() }
        let session = SessionInfo(
            id: "c-1", name: "demo-c1", projectPath: h.projectPath, status: .idle, lastActivity: h.clock.now, task: nil, agent: .codex)
        try h.store.upsert(session)
        let look = Task { await h.engine.lookForCodexDialog(in: session) }
        #expect(await eventually { reading.withLock { $0 } })
        _ = await h.engine.handleHook(h.event(.stop, session: "c-1"))
        release.signal()
        await look.value
        #expect(await h.engine.dialogState.trust.isEmpty)
    }
}

/// R1 L1-1: `/restart`, `/exit`, `/quit` and `/model …` are typed, with an Enter, only into
/// an idle session that shows its agent's prompt.
@Suite struct TypedCommandSafetyTests {
    private func pane(_ session: SessionInfo) -> String { "=\(session.name):" }

    /// The review's scenario: an idle-status session sits on a native dialog nobody
    /// recognised, and one "update" would type into every such pane.
    @Test func anUpdateTypesNothingIntoASessionSittingOnADialog() async throws {
        try await withLifecycle { h in
            let recorder = await h.subscribe()
            let old = SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, launchedVersion: "2.1.300")
            let onDialog = try await h.addSession(launch: old)
            h.tmux.screens(onDialog.name, [DialogScreens.permission])
            let atPrompt = try await h.addSession(id: "ok", launch: SessionLaunch(sessionId: "ok", conversationId: "ok", launchedVersion: "2.1.300"))
            try await h.addSession(id: "errored", status: .errored, launch: SessionLaunch(sessionId: "errored", launchedVersion: "2.1.300"))
            #expect(await h.engine.handle(.updateAgent(agent: .claude)).isEmpty)
            // The dialog's pane was read and left alone; only the session at its prompt was typed into.
            #expect(h.tmux.calls.filter { $0.contains(pane(onDialog)) } == [["capture-pane", "-p", "-t", pane(onDialog)]])
            #expect(h.tmux.calls.filter { $0.contains(pane(atPrompt)) } == LifecycleHarness.typed(atPrompt.name, "/restart"))
            #expect(h.tmux.calls.filter { $0.first == "send-keys" }.count == 2)
            #expect(await recorder.waitForMessage { $0 == .agentUpdate(
                agent: .claude, phase: .succeeded,
                message: "Restarted 1 session(s) on 2.1.332; 1 session(s) that are not idle can restart once they are.") })
        }
    }

    @Test func aRestartOnAnyScreenButThePromptIsRefused() async throws {
        let screens = [
            DialogScreens.permission, DialogScreens.trust(selectingYes: true), DialogScreens.working, "", "Loading…\n",
            "Allow the MCP server \"db\"?\n❯ 1. Allow\n  2. Deny\n",
        ]
        for screen in screens {
            try await withLifecycle { h in
                let session = try await h.addSession()
                h.tmux.screens(session.name, [screen])
                #expect(await h.engine.handle(.restartSession(sessionId: session.id)) == [.error(HostEngine.notAtPromptReason)])
                #expect(h.tmux.calls == [["capture-pane", "-p", "-t", pane(session)]])
            }
        }
    }

    @Test func onlyAnIdleUnflaggedSessionIsTypedInto() async throws {
        try await withLifecycle { h in
            for status in [SessionStatus.errored, .done, .interrupted] {
                let session = try await h.addSession(id: "s-\(status.rawValue)", status: status)
                #expect(await h.engine.handle(.restartSession(sessionId: session.id)) == [.error(HostEngine.notIdleReason)])
            }
            // Flagged as needing the user: a screen nobody recognised, a trust question, a
            // Codex session that has not reported a hook yet.
            let stuck = try await h.addSession(id: "stuck")
            await h.engine.apply(.unrecognised, to: stuck.id, stalled: true)
            let asking = try await h.addSession(id: "asking")
            await h.engine.setTrustPrompt(.folder, for: asking.id)
            let fresh = try await h.addSession(
                id: "fresh", agent: .codex, launch: SessionLaunch(sessionId: "fresh", conversationId: Fake.codexThread, model: "gpt-6.2-sol"),
                hooked: false)
            for session in [stuck, asking, fresh] {
                #expect(await h.engine.handle(.restartSession(sessionId: session.id)) == [.error(HostEngine.notAtPromptReason)])
                #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high"))
                    == [.error(HostEngine.notAtPromptReason)])
            }
            #expect(h.tmux.calls.isEmpty)
        }
    }

    @Test func aRelaunchThatMayNotTypeLeavesThePaneAsItWas() async throws {
        try await withLifecycle { h in
            _ = await h.engine.handle(.listAgents)
            let session = try await h.addSession(id: "c", agent: .codex, launch: SessionLaunch(
                sessionId: "c", conversationId: Fake.codexThread, model: "gpt-6.2-sol"))
            h.tmux.screens(session.name, ["Allow command?\n› 1. Yes\n  2. No\n"])
            #expect(await h.engine.handle(.restartSession(sessionId: "c")) == [.error(HostEngine.notAtPromptReason)])
            // Nothing typed, nothing respawned, and the pane ends with its agent again.
            #expect(h.tmux.calls == [
                ["set-option", "-w", "-t", pane(session), "remain-on-exit", "on"],
                ["capture-pane", "-p", "-t", pane(session)],
                ["set-option", "-w", "-t", pane(session), "remain-on-exit", "off"],
            ])
            // The model command too.
            #expect(await h.engine.handle(.setSessionModel(sessionId: "c", model: nil, effort: "high"))
                == [.error(HostEngine.notAtPromptReason)])
            #expect(!h.tmux.calls.contains { $0.first == "send-keys" || $0.first == "respawn-pane" })
        }
    }

    @Test func theEffortSliderIsNotOpenedOnADialog() async throws {
        try await withLifecycle { h in
            let session = try await h.addSession(launch: SessionLaunch(sessionId: Fake.claudeId, conversationId: Fake.claudeId, effort: "medium"))
            // The effort footer is on screen, but so is a question.
            h.tmux.screens(session.name, [DialogScreens.permission + " ◐ medium · /effort\n"])
            #expect(await h.engine.handle(.setSessionModel(sessionId: session.id, model: nil, effort: "high"))
                == [.error(HostEngine.notAtPromptReason)])
            #expect(!h.tmux.calls.contains { $0.first == "send-keys" || $0.first == "respawn-pane" })
        }
    }
}
