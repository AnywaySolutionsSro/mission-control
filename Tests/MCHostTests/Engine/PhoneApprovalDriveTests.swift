import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// "Approve from phone" over the agents' protocols: the phone approves only a request that
/// runs inside the session's checkout, judged from the live request, and may always deny.
@Suite(.timeLimit(.minutes(3))) struct PhoneApprovalDriveTests {
    private func hash(_ record: DecisionRecord) -> String {
        PhoneToken.commandHash(of: record.detail, notes: record.notes)
    }

    @Test func thePhoneApprovesOnlyInsideTheCheckout() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let project = rig.h.projectPath
        let sub = project + "/Tests"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let sibling = project + "-evil"
        try FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/out", withDestinationPath: "/tmp")
        // Inside: approved, and recorded as the phone's.
        for (index, cwd) in [project, sub].enumerated() {
            let inside = try await rig.ask(Asked.bash("npm test unit", id: "in\(index)", cwd: cwd))
            #expect(await rig.engine.runsInCheckout(inside))
            #expect(await rig.engine.decideFromPhone(id: inside.id, verdict: .allow, commandHash: hash(inside)) == .decided)
            #expect(try rig.stored(inside).decidedBy == .phone)
        }
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil), .allow(scope: .once, switchMode: nil)])
        // Outside, unknown, climbing out, a sibling with the same prefix, a link out: deny only.
        let outside: [String?] = ["/tmp", "/", nil, "relative/dir", "", project + "/../..", sibling, project + "/out"]
        for (index, cwd) in outside.enumerated() {
            let record = try await rig.ask(Asked.bash("npm test unit", id: "out\(index)", cwd: cwd))
            #expect(await !rig.engine.runsInCheckout(record))
            #expect(await rig.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash(record)) == .notApprovable)
            #expect(try rig.stored(record).status == .pending)
            // Deny is always allowed.
            #expect(await rig.engine.decideFromPhone(id: record.id, verdict: .deny, commandHash: hash(record)) == .decided)
            let denied = try rig.stored(record)
            #expect(denied.status == .denied && denied.decidedBy == .phone && denied.reason == HostEngine.phoneDenyReason)
        }
        #expect(rig.stub.calls.answers.count == 2 + outside.count)
        #expect(rig.stub.calls.answers.dropFirst(2).allSatisfy { $0 == .deny(message: HostEngine.phoneDenyReason) })
    }

    @Test func thePhoneNeverApprovesWhatOnlyTheLaptopMay() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let cwd = rig.h.projectPath
        // Escalated by a rule, in the background, asking for more, or not a plain test run.
        let escalated = try await rig.ask(Asked.bash("git push origin main", id: "a", cwd: cwd))
        let background = try await rig.ask(Asked.tool("Bash", ["command": "npm test unit", "run_in_background": true], id: "b", cwd: cwd))
        let more = try await rig.ask(Asked.tool("Bash", ["command": "npm test unit"], id: "c", cwd: cwd, escalate: true))
        let form = try await rig.ask(Asked.form())
        #expect(background.notes == ["in background"])
        for record in [escalated, background, more, form] {
            #expect(await rig.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash(record)) == .notApprovable)
            #expect(try rig.stored(record).status == .pending)
        }
        // A button made for another command, or for the command without its notes, decides nothing.
        #expect(await rig.engine.decideFromPhone(id: background.id, verdict: .deny, commandHash: PhoneToken.commandHash(of: "npm test unit")) == .commandChanged)
        #expect(await rig.engine.decideFromPhone(id: UUID(), verdict: .deny, commandHash: "") == .notPending)
        #expect(rig.stub.calls.answers.isEmpty)
        // A phone answer that cannot be recorded or delivered is not reported as decided.
        try rig.h.breakUpdates("decisions")
        #expect(await rig.engine.decideFromPhone(id: escalated.id, verdict: .deny, commandHash: hash(escalated)) == .failed)
        #expect(rig.stub.calls.answers.isEmpty)
    }

    /// An approve from the phone of a request that no longer reads as its push showed it is
    /// denied, and the phone is told: it is never reported as approved.
    @Test func anApproveThatBecameADenyIsToldToThePhone() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.bash("npm test unit", cwd: rig.h.projectPath))
        #expect(await eventually { rig.h.poster.posted == ["demo · Bash needs you"] })
        // The stored card now names another test run than the request the agent waits on.
        try rig.h.store.rawDatabase.execute(
            "UPDATE decisions SET detail = 'npm test other', headline = 'demo · Bash: npm test other' WHERE id = ?",
            [.text(record.id.uuidString)])
        let shown = try rig.stored(record)
        #expect(await rig.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash(shown)) == .changed)
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.changedReason)])
        #expect(try rig.stored(record).decidedBy == .rule(HostEngine.changedRule))
        #expect(await eventually {
            rig.h.poster.posted.last == "demo · not approved from the phone: the request changed, so it was denied"
        })
    }

    /// What "for this session" would add does not stop the phone from allowing a test run
    /// once; any other note does.
    @Test func aSessionOfferDoesNotKeepThePhoneFromAllowingOnce() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.bash("npm test unit", cwd: rig.h.projectPath, sessionScope: true))
        #expect(record.notes == [Asked.sessionNote] && PhoneScope.mayApprove(record))
        #expect(await rig.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash(record)) == .decided)
        // Once, never for the session.
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
    }

    @Test func aSessionThatIsGoneHasNoCheckoutToRunIn() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let orphan = DecisionRecord(
            id: UUID(), sessionId: "nobody", requestId: UUID().uuidString, toolName: "Bash", headline: "demo · Bash: npm test",
            detail: "npm test", status: .pending, decidedBy: nil, reason: nil, createdAt: rig.h.clock.now, decidedAt: nil,
            ruleReason: HostEngine.undecidedReason)
        try rig.h.store.insert(orphan)
        #expect(await !rig.engine.runsInCheckout(orphan))
        #expect(await rig.engine.decideFromPhone(id: orphan.id, verdict: .allow, commandHash: hash(orphan)) == .notApprovable)
    }
}
