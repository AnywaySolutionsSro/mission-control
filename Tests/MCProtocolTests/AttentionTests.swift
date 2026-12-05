import Foundation
import MCProtocol
import Testing

/// G6: the attention kinds and the coalescer shared by the client and the host.
@Suite struct AttentionKindTests {
    @Test func prioritiesPutApprovalsAndQuestionsFirstThenErrorsFinishedStuck() {
        let order = AttentionKind.allCases.sorted { $0.priority < $1.priority }
        #expect(order.first == .approval)
        #expect(AttentionKind.approval.priority < AttentionKind.question.priority)
        for kind in [AttentionKind.errored, .loginRequired, .limitReached] {
            #expect(kind.priority > AttentionKind.question.priority)
            #expect(kind.priority < AttentionKind.finished.priority)
        }
        #expect(AttentionKind.finished.priority < AttentionKind.stuck.priority)
    }

    @Test func everyKindHasATitleAndNotifiesOnTheMacByDefault() {
        let titles = AttentionKind.allCases.map(\.title)
        #expect(Set(titles).count == AttentionKind.allCases.count)
        #expect(titles.allSatisfy { !$0.isEmpty })
        #expect(AttentionKind.allCases.allSatisfy { $0.notifiesByDefault })
    }

    @Test func phonePushesDefaultToApprovalQuestionErrorAndLoginOnly() {
        let pushed = Set(AttentionKind.allCases.filter(\.pushesByDefault))
        #expect(pushed == [.approval, .question, .errored, .loginRequired])
    }

    @Test func kindsByNameIgnoreUnknownNames() {
        #expect(AttentionKind.kinds(named: ["finished", "nonsense", "stuck", ""]) == [.finished, .stuck])
        // The terminal engine's kind, still in settings an older build saved.
        #expect(AttentionKind.kinds(named: ["needsTerminal", "approval"]) == [.approval])
        #expect(AttentionKind.kinds(named: []).isEmpty)
    }
}

@Suite struct AttentionCoalescerTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func oneAlertPerSessionAndKindEveryTwoMinutes() {
        var gate = AttentionCoalescer()
        #expect(gate.window == 120)
        let r1 = gate.admit(sessionId: "a", kind: .errored, at: start)
        #expect(r1)
        let r2 = gate.admit(sessionId: "a", kind: .errored, at: start.addingTimeInterval(119))
        #expect(!r2)
        let r3 = gate.admit(sessionId: "b", kind: .errored, at: start.addingTimeInterval(1))
        #expect(r3)
        let r4 = gate.admit(sessionId: "a", kind: .stuck, at: start.addingTimeInterval(2))
        #expect(r4)
        let r5 = gate.admit(sessionId: "a", kind: .errored, at: start.addingTimeInterval(120))
        #expect(r5)
    }

    @Test func aQuestionRightAfterAFinishedTurnIsTheSameNews() {
        var gate = AttentionCoalescer()
        let r6 = gate.admit(sessionId: "a", kind: .finished, at: start)
        #expect(r6)
        let r7 = gate.admit(sessionId: "a", kind: .question, at: start.addingTimeInterval(60))
        #expect(!r7)
    }

    @Test func aClockThatWentBackwardsLetsTheAlertThrough() {
        var gate = AttentionCoalescer(window: 60)
        let r8 = gate.admit(sessionId: "a", kind: .errored, at: start)
        #expect(r8)
        let r9 = gate.admit(sessionId: "a", kind: .errored, at: start.addingTimeInterval(-10))
        #expect(r9)
    }

    @Test func oldEntriesArePrunedOnceTheTableGrows() {
        var gate = AttentionCoalescer(window: 10)
        for n in 0..<300 {
            let r10 = gate.admit(sessionId: "s-\(n)", kind: .finished, at: start.addingTimeInterval(Double(n)))
            #expect(r10)
        }
        // Each admit past the threshold keeps only the last window's entries.
        let r11 = gate.admit(sessionId: "s-0", kind: .finished, at: start.addingTimeInterval(300))
        #expect(r11)
    }
}
