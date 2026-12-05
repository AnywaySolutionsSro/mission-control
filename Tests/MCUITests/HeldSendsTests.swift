import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Messages typed while the Studio is out of reach (spec R26): bounded, cancellable, sent
/// in order under the `clientId` they were held with.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct HeldSendsTests {
    var session: String { FlakyHost.session }

    private func held(_ n: Int, session: String = "s-1") -> HeldSend {
        HeldSend(id: Fixtures.id(n), sessionId: session, text: "m\(n)", heldAt: Fixtures.now)
    }

    // MARK: The value

    @Test func heldSendsAreBoundedInOrderAndPrunedBySession() throws {
        var sends = HeldSends()
        for n in 0..<HeldSends.capacity {
            sends = try #require(sends.adding(held(n, session: n.isMultiple(of: 2) ? "s-1" : "s-2")))
        }
        #expect(sends.adding(held(99)) == nil)
        #expect(sends.held(for: "s-1").map(\.text) == stride(from: 0, to: HeldSends.capacity, by: 2).map { "m\($0)" })
        let shorter = sends.removing(Fixtures.id(4))
        #expect(shorter.items.count == HeldSends.capacity - 1)
        #expect(shorter.removing(UUID()) == shorter)
        let (kept, dropped) = sends.pruned { $0 == "s-2" }
        #expect(kept.items.allSatisfy { $0.sessionId == "s-2" })
        #expect(dropped.count == HeldSends.capacity / 2)
        #expect(HeldSends().pruned { _ in false }.dropped.isEmpty)
    }

    @Test func aHeldMessageGoesWithItsIdAndMentions() {
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        let plain = held(1)
        #expect(plain.message == .sendText(sessionId: "s-1", text: "m1", clientId: Fixtures.id(1), mentions: nil))
        let mentioned = HeldSend(id: Fixtures.id(2), sessionId: "s-1", text: "see @README.md", mentions: [file], heldAt: Fixtures.now)
        #expect(mentioned.message == .sendText(sessionId: "s-1", text: "see @README.md", clientId: Fixtures.id(2), mentions: [file]))
    }

    // MARK: The model

    @Test func heldSendsAreBoundedAndCancellable() throws {
        let host = FlakyHost()
        host.drop()
        for n in 0..<HeldSends.capacity {
            host.type("m\(n)")
        }
        #expect(host.model.toast == nil)
        host.type("one too many")
        // Refused: the draft stays, and the user is told why.
        #expect(host.model.toast?.message == HeldSends.fullMessage)
        #expect(host.model.composerDraft(for: session) == "one too many")
        #expect(host.model.held(for: session).count == HeldSends.capacity)
        // Cancel takes one back into the composer, after what is there.
        let second = try #require(host.model.held(for: session).dropFirst().first)
        host.model.cancelHeld(second.id, sessionId: session)
        #expect(host.model.held(for: session).count == HeldSends.capacity - 1)
        #expect(!host.model.held(for: session).contains { $0.id == second.id })
        #expect(host.model.composerDraft(for: session) == "one too many\nm1")
        // Another session's id, or one not held, changes nothing.
        host.model.cancelHeld(second.id, sessionId: session)
        host.model.cancelHeld(host.model.held(for: session)[0].id, sessionId: "s-other")
        #expect(host.model.held(for: session).count == HeldSends.capacity - 1)
        host.restore()
        #expect(host.agentUserLines.count == HeldSends.capacity - 1)
        #expect(!host.agentUserLines.contains("m1"))
    }

    @Test func aCancelledMessageBringsBackItsMentions() throws {
        let host = FlakyHost()
        host.drop()
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        #expect(host.model.sendText(sessionId: session, text: "see @README.md", mentions: [file]))
        let send = try #require(host.model.held(for: session).first)
        #expect(send.mentions == [file])
        host.model.cancelHeld(send.id, sessionId: session)
        #expect(host.model.composerDraft(for: session) == "see @README.md")
        #expect(host.model.composerMentions[session] == [file])
    }

    @Test func theSessionViewDrawsHeldMessagesAndCancels() throws {
        let host = FlakyHost()
        host.drop()
        host.type("wait for me")
        let send = try #require(host.model.held(for: session).first)
        var cancelled: [UUID] = []
        let view = HeldSendsView(sends: host.model.held(for: session)) { cancelled.append($0) }
        #expect(view.sends == [send])
        HeldSendRow(send: send) { cancelled.append($0) }.cancel()
        #expect(cancelled == [send.id])
    }

    @Test func aFailedLinkHoldsNothing() {
        let host = FlakyHost()
        host.model.apply(.failed("Update Octopod on this Mac"))
        #expect(host.model.composerState(session) == .disconnected)
        #expect(!host.model.sendText(sessionId: session, text: "x"))
        #expect(host.model.heldSends.isEmpty)
        // An ended session's composer is ended, whatever the link.
        #expect(host.model.composerState("s-gone") == .ended)
    }
}
