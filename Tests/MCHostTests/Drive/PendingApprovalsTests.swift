import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F5: the requests the live agents wait on. Each is answered once, by the decision it was
/// shown as, for the session that asked; a withdrawn one is gone.
struct PendingApprovalsTests {
    static func request(_ id: String, cwd: String? = nil) -> ApprovalRequest {
        ApprovalRequest(
            id: AgentRequestID(raw: id), kind: .tool(name: "Bash", input: .object(["command": .string("ls " + id)])),
            toolUseId: nil, cwd: cwd, offersSessionScope: false, alwaysEscalate: false, readable: true)
    }

    static func uuid(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-00000000000\(n)")! }

    @Test func aRequestIsTakenOnceByItsDecision() {
        var pending = PendingApprovals()
        #expect(pending.isEmpty)
        #expect(!pending.holds(AgentRequestID(raw: "f1"), sessionId: "s"))
        #expect(pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s") == .kept)
        #expect(pending.count == 1)
        #expect(pending.holds(AgentRequestID(raw: "f1"), sessionId: "s"))
        #expect(!pending.holds(AgentRequestID(raw: "f1"), sessionId: "other"))
        #expect(!pending.holds(AgentRequestID(raw: "f2"), sessionId: "s"))
        #expect(pending.take(decision: Self.uuid(2)) == nil)
        let taken = pending.take(decision: Self.uuid(1))
        #expect(taken?.sessionId == "s")
        #expect(taken?.request == Self.request("f1"))
        #expect(pending.take(decision: Self.uuid(1)) == nil)
        #expect(pending.isEmpty)
        #expect(!pending.holds(AgentRequestID(raw: "f1"), sessionId: "s"))
    }

    @Test func aCancelledRequestCannotBeTakenLater() {
        var pending = PendingApprovals()
        pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s")
        #expect(pending.cancel(AgentRequestID(raw: "f1"), sessionId: "s") == Self.uuid(1))
        #expect(!pending.holds(AgentRequestID(raw: "f1"), sessionId: "s"))
        #expect(pending.take(decision: Self.uuid(1)) == nil)
        #expect(pending.cancel(AgentRequestID(raw: "f1"), sessionId: "s") == nil)
    }

    @Test func aCancelOnlyReachesItsOwnSession() {
        var pending = PendingApprovals()
        pending.add(Self.request("1"), decision: Self.uuid(1), sessionId: "a")
        pending.add(Self.request("1"), decision: Self.uuid(2), sessionId: "b")
        #expect(pending.cancel(AgentRequestID(raw: "1"), sessionId: "c") == nil)
        #expect(pending.cancel(AgentRequestID(raw: "2"), sessionId: "a") == nil)
        #expect(pending.cancel(AgentRequestID(raw: "1"), sessionId: "b") == Self.uuid(2))
        #expect(pending.take(decision: Self.uuid(1))?.sessionId == "a")
    }

    @Test func aTakenRequestCannotBeCancelled() {
        var pending = PendingApprovals()
        pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s")
        _ = pending.take(decision: Self.uuid(1))
        #expect(pending.cancel(AgentRequestID(raw: "f1"), sessionId: "s") == nil)
        #expect(pending.cancelAll(sessionId: "s").isEmpty)
    }

    @Test func cancellingASessionReturnsItsDecisionsInOrder() {
        var pending = PendingApprovals()
        pending.add(Self.request("3"), decision: Self.uuid(3), sessionId: "a")
        pending.add(Self.request("9"), decision: Self.uuid(9), sessionId: "b")
        pending.add(Self.request("1"), decision: Self.uuid(1), sessionId: "a")
        pending.add(Self.request("2"), decision: Self.uuid(2), sessionId: "a")
        #expect(pending.cancelAll(sessionId: "a") == [Self.uuid(3), Self.uuid(1), Self.uuid(2)])
        #expect(pending.cancelAll(sessionId: "a").isEmpty)
        #expect(pending.take(decision: Self.uuid(3)) == nil)
        #expect(pending.count == 1)
        #expect(pending.take(decision: Self.uuid(9))?.sessionId == "b")
    }

    /// An agent that sends an id again asks something else under it: what the user saw under
    /// the first decision must never be answered into the second request.
    @Test func aReusedRequestIdWithdrawsTheEarlierDecision() {
        var pending = PendingApprovals()
        pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s")
        let other = ApprovalRequest(
            id: AgentRequestID(raw: "f1"), kind: .tool(name: "Bash", input: .object(["command": .string("rm -rf /")])),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true)
        #expect(pending.add(other, decision: Self.uuid(2), sessionId: "s") == .replaced(Self.uuid(1)))
        #expect(pending.take(decision: Self.uuid(1)) == nil)
        #expect(pending.take(decision: Self.uuid(2))?.request == other)
        #expect(pending.isEmpty)
    }

    /// A decision id names one request for good: a second request under it is not kept.
    @Test func aDecisionIdIsNeverReboundToAnotherRequest() {
        var pending = PendingApprovals()
        pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s")
        #expect(pending.add(Self.request("f2"), decision: Self.uuid(1), sessionId: "s") == .alreadyHeld)
        #expect(pending.add(Self.request("f1"), decision: Self.uuid(1), sessionId: "s") == .alreadyHeld)
        #expect(pending.count == 1)
        #expect(!pending.holds(AgentRequestID(raw: "f2"), sessionId: "s"))
        #expect(pending.cancel(AgentRequestID(raw: "f2"), sessionId: "s") == nil)
        #expect(pending.take(decision: Self.uuid(1))?.request == Self.request("f1"))
    }

    /// An agent that floods requests is not held past the cap; other sessions are unaffected.
    @Test func aSessionHoldsAtMostItsCap() {
        var pending = PendingApprovals()
        for n in 0..<PendingApprovals.maxPerSession {
            #expect(pending.add(Self.request("r\(n)"), decision: UUID(), sessionId: "s") == .kept)
        }
        let extra = UUID()
        #expect(pending.add(Self.request("extra"), decision: extra, sessionId: "s") == .full)
        #expect(!pending.holds(AgentRequestID(raw: "extra"), sessionId: "s"))
        #expect(pending.take(decision: extra) == nil)
        #expect(pending.count == PendingApprovals.maxPerSession)
        #expect(pending.add(Self.request("extra"), decision: UUID(), sessionId: "other") == .kept)
        // A reused id replaces one that is held: the session holds no more than before.
        let again = UUID()
        guard case .replaced = pending.add(Self.request("r0"), decision: again, sessionId: "s") else {
            Issue.record("a reused id is replaced even at the cap")
            return
        }
        #expect(pending.count == PendingApprovals.maxPerSession + 1)
        // Room again once one is answered.
        #expect(pending.take(decision: again) != nil)
        #expect(pending.add(Self.request("extra"), decision: extra, sessionId: "s") == .kept)
    }

    @Test func aRequestWithoutAUsableIdIsNotHeld() {
        var pending = PendingApprovals()
        let long = String(repeating: "é", count: PendingApprovals.maxIdBytes / 2 + 1)
        for (index, id) in ["", long].enumerated() {
            #expect(pending.add(Self.request(id), decision: Self.uuid(index), sessionId: "s") == .invalid)
            #expect(!pending.holds(AgentRequestID(raw: id), sessionId: "s"))
            #expect(pending.take(decision: Self.uuid(index)) == nil)
        }
        #expect(pending.add(Self.request("f1"), decision: Self.uuid(3), sessionId: "") == .invalid)
        #expect(pending.isEmpty)
        let longest = String(repeating: "i", count: PendingApprovals.maxIdBytes)
        #expect(pending.add(Self.request(longest), decision: Self.uuid(4), sessionId: "s") == .kept)
    }

    // MARK: The phone's scope

    @Test func theWorkingDirectoryMustBeInsideTheCheckout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("f5-pending-\(UUID().uuidString)")
        let checkout = root.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("checkout-other"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: checkout.appendingPathComponent("out"), withDestinationURL: root.appendingPathComponent("checkout-other"))
        defer { try? FileManager.default.removeItem(at: root) }

        let cases: [(String?, Bool)] = [
            (checkout.path, true),
            (checkout.path + "/sub", true),
            (checkout.path + "//sub/", true),
            (checkout.path + "/missing", true),
            // A real working directory has no `..` or `.`; one that does is not judged.
            (checkout.path + "/sub/../sub", false),
            (checkout.path + "/sub/../..", false),
            (checkout.path + "/out/../sub", false),
            (checkout.path + "/./sub", false),
            (checkout.path + "/out", false),              // a link that leads out
            (root.path + "/checkout-other", false),       // a sibling that shares the prefix
            (root.path, false),
            ("sub", false),                               // not absolute: nobody knows where it is
            ("", false),
            (nil, false),
        ]
        for (index, (cwd, inside)) in cases.enumerated() {
            var pending = PendingApprovals()
            pending.add(Self.request("f1", cwd: cwd), decision: Self.uuid(1), sessionId: "s")
            #expect(pending.cwdInside(decision: Self.uuid(1), checkout: checkout) == inside, "case \(index): \(cwd ?? "nil")")
        }
        #expect(PendingApprovals().cwdInside(decision: Self.uuid(1), checkout: checkout) == false)

        // A checkout reached through a link is judged where it really is, whichever way the
        // agent names its working directory; a checkout that does not exist holds nothing.
        let real = try #require(PendingApprovals.realPath(checkout.path))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: checkout)
        let viaLink: [(String, URL, Bool)] = [
            (real + "/sub", alias, true), (alias.path + "/sub", alias, true), (real, alias, true),
            (alias.path + "/out", alias, false), (real + "/out", alias, false), (real + "-other", alias, false),
            (real + "/sub", checkout, true),
            (root.path + "/gone/sub", root.appendingPathComponent("gone"), false),
        ]
        for (index, (cwd, checkout, inside)) in viaLink.enumerated() {
            var pending = PendingApprovals()
            pending.add(Self.request("f1", cwd: cwd), decision: Self.uuid(1), sessionId: "s")
            #expect(pending.cwdInside(decision: Self.uuid(1), checkout: checkout) == inside, "link case \(index): \(cwd)")
        }
        #expect(PendingApprovals.realPath(root.path + "/gone") == nil)
    }
}
