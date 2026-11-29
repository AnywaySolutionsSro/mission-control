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
@Suite(.timeLimit(.minutes(1)))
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

    /// `y` resolves the card at once and gives the keyboard back to the composer; the host's
    /// answer only confirms it.
    @Test func approvingResolvesTheCardBeforeTheHostAnswers() {
        let h = LoopHarness(pending: true)
        #expect(h.model.jumpToApproval())
        let id = LoopHarness.approvalId
        var allowed = false
        let cost = PerfHarness.cost { allowed = h.model.perform(.approvalAllow) }
        #expect(allowed)
        #expect(cost <= FeelBudget.allowed(FeelBudget.frame), "\(cost)")
        #expect(h.model.isResolving(id))
        #expect(h.model.sessionDecisions(for: Self.a).isEmpty)
        #expect(h.model.focus.current == .composer(sessionId: Self.a))
        #expect(h.sent == [.decide(id: id, verdict: .allow, message: nil)])
    }
}
