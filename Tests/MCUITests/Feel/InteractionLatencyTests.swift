import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Spec §8a.1, the interactions that are local on the MacBook: a session switch, palette
/// filtering and approving. Each is timed as the CPU time of the main thread
/// (`PerfHarness`: a busy machine does not make it look slow) against its `FeelBudget` with
/// the gate's headroom, and each also has an assertion that does not depend on the machine:
/// nothing on these paths waits for the host.
@MainActor
@Suite(.timeLimit(.minutes(15)))
struct InteractionLatencyTests {
    static let a = LoopHarness.shown
    static let b = LoopHarness.next

    /// `b` was opened before, so its conversation is cached.
    func warmHarness() -> LoopHarness {
        let h = LoopHarness()
        h.model.switchToSession(Self.b)
        h.model.apply(.timeline(sessionId: Self.b, items: LoopHarness.conversation, reset: true))
        h.model.switchToSession(Self.a)
        return h
    }

    @Test func aWarmSwitchDrawsAndFocusesWithinBudget() {
        let h = warmHarness()
        var costs: [Duration] = []
        for _ in 0..<20 {
            h.model.switchToSession(Self.a)
            h.clearOutbox()
            costs.append(PerfHarness.cost { h.model.switchToSession(Self.b) })
            // Nothing waited for: only the watch of the conversation shown.
            #expect(h.outbox.allSatisfy { $0.isWatch })
            #expect(!h.outbox.isEmpty)
        }
        let median = costs.sorted()[costs.count / 2]
        #expect(median <= FeelBudget.allowed(FeelBudget.warmSwitch), "\(median)")
        #expect(h.model.focus.current == .composer(sessionId: Self.b))
        #expect(ConversationPhase.of(h.model.timelines[Self.b]) == .rows)
    }

    /// A session never opened shows its skeleton at once and takes typing before its
    /// conversation arrives.
    @Test func aColdSwitchShowsASkeletonAndTakesTyping() {
        let h = LoopHarness()
        h.clearOutbox()
        h.model.switchToSession(LoopHarness.waiting)
        #expect(ConversationPhase.of(h.model.timelines[LoopHarness.waiting]) == .loading)
        #expect(h.model.focus.current == .composer(sessionId: LoopHarness.waiting))
        #expect(h.outbox.allSatisfy { $0.isWatch })
        _ = KeyScript.run([], typing: ["h"], on: h.model)
        #expect(h.model.composerDraft(for: LoopHarness.waiting) == "h")
        // The conversation comes later and changes neither the draft nor the focus.
        h.model.apply(.timeline(sessionId: LoopHarness.waiting, items: LoopHarness.conversation, reset: true))
        #expect(ConversationPhase.of(h.model.timelines[LoopHarness.waiting]) == .rows)
        #expect(h.model.composerDraft(for: LoopHarness.waiting) == "h")
        #expect(h.model.focus.current == .composer(sessionId: LoopHarness.waiting))
    }

    static let big = SessionCatalog(
        sessionId: a,
        commands: (0..<500).map { n in
            AgentCommandInfo(
                name: "command-\(n)", summary: n % 7 == 0 ? "Review the changes" : "Does thing \(n)", argumentHint: nil,
                aliases: [], source: n % 3 == 0 ? .skill : .builtin, route: .passthrough, changesUserConfig: false)
        },
        agents: [], models: [], modes: [], mcp: [])

    @Test func thePaletteFiltersFiveHundredCommandsWithinBudget() {
        let rows = CommandPalette.rows(catalog: Self.big, agent: .claude, query: "rev")
        #expect(!rows.isEmpty)
        let full = PerfHarness.median { _ = CommandPalette.rows(catalog: Self.big, agent: .claude, query: "rev") }
        #expect(full <= FeelBudget.allowed(FeelBudget.filterKeystroke), "\(full)")
        // A keystroke in the open palette ranks the session's prebuilt rows.
        let h = LoopHarness()
        h.model.apply(.sessionCatalog(Self.big))
        let index = h.model.paletteIndex(for: Self.a)
        #expect(!index.ranked(query: "rev", limit: 50).rows.isEmpty)
        let keystroke = PerfHarness.median { _ = index.ranked(query: "rev", limit: 50) }
        #expect(keystroke <= FeelBudget.allowed(FeelBudget.filterKeystroke), "\(keystroke)")
    }

    /// The median CPU cost of `act` over `runs` fresh set-ups (`setUp` is not timed).
    func medianCost<Subject>(runs: Int = 9, _ setUp: () -> Subject, _ act: (Subject) -> Void) -> Duration {
        let costs = (0..<runs).map { _ in
            let subject = setUp()
            return PerfHarness.cost { act(subject) }
        }
        return costs.sorted()[runs / 2]
    }

    /// `y` resolves the card at once and gives the keyboard back to the composer; the host's
    /// answer only confirms it.
    @Test func approvingResolvesTheCardBeforeTheHostAnswers() {
        let onTheCard = {
            let h = LoopHarness(pending: true)
            _ = h.model.jumpToApproval()
            return h
        }
        let cost = medianCost(onTheCard) { _ = $0.model.perform(.approvalAllow) }
        #expect(cost <= FeelBudget.allowed(FeelBudget.frame), "\(cost)")
        let h = onTheCard()
        let id = LoopHarness.approvalId
        #expect(h.model.focus.current == .approval(id))
        #expect(h.model.perform(.approvalAllow))
        #expect(h.model.isResolving(id))
        #expect(h.model.sessionDecisions(for: Self.a).isEmpty)
        #expect(h.model.focus.current == .composer(sessionId: Self.a))
        #expect(h.sent == [.decide(id: id, verdict: .allow, message: nil)])
    }

    // MARK: The Agents view (spec §8a.1, the Interrupt row: "Stopping…" at once)

    static let task = BackgroundTaskInfo(id: "b1", kind: .shell, summary: "npm run dev")
    static let openAgents = KeyInput(key: "a", modifiers: [.command, .shift])

    /// ⇧⌘A, ↓ to the task: the Agents view with the background task highlighted.
    func onTheTask() -> LoopHarness {
        let h = LoopHarness(status: .working, tasks: [Self.task])
        _ = KeyScript.run([Self.openAgents, .down], on: h.model)
        #expect(h.model.selectedAgentRow?.id == "task:b1")
        h.clearOutbox()
        return h
    }

    /// `x` shows "Stopping…" on the row and sends the stop in the same key press; the host's
    /// answer only turns it into "Stopped".
    @Test func stoppingATaskShowsStoppingAtOnce() throws {
        let cost = medianCost(onTheTask) { _ = KeyScript.run([.character("x")], on: $0.model) }
        #expect(cost <= FeelBudget.allowed(FeelBudget.frame), "\(cost)")
        let h = onTheTask()
        let result = KeyScript.run([.character("x")], on: h.model)
        #expect(result.chords == 1)
        #expect(h.model.selectedAgentRow?.noteText == "Stopping…")
        guard case .runCommand(let session, .stopTask(id: "b1"), _, let request) = try #require(result.outbox.first) else {
            Issue.record("no stop: \(result.outbox)")
            return
        }
        #expect(session == Self.a && result.outbox.count == 1)
        h.model.apply(.commandOutput(sessionId: Self.a, command: .stopTask, output: .done, requestId: request))
        #expect(h.model.agentsView.stops[Self.a]?.last == AgentStopRecord(taskId: "b1", outcome: .stopped))
        #expect(h.model.selectedAgentRow?.noteText == nil)
    }

    /// Return on a Claude task asks for its output in the same key press; the view closes at
    /// once and nothing waits for the answer.
    @Test func askingForATasksOutputSendsAtOnce() {
        let cost = medianCost(onTheTask) { _ = KeyScript.run([.return], on: $0.model) }
        #expect(cost <= FeelBudget.allowed(FeelBudget.frame), "\(cost)")
        let h = onTheTask()
        let result = KeyScript.run([.return], on: h.model)
        #expect(result.chords == 1)
        #expect(h.model.agentsView.open == nil)
        guard case .runCommand(let session, .taskOutput(id: "b1"), _, _) = result.outbox.first else {
            Issue.record("no output request: \(result.outbox)")
            return
        }
        #expect(session == Self.a && result.outbox.count == 1)
    }
}
