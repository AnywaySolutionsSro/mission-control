import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A plan the agent wants approved (`ExitPlanMode`): pending with the plan's text, approved
/// only by the user at the laptop, optionally switching the mode, and never into bypass.
@Suite(.timeLimit(.minutes(3))) struct PlanApprovalEngineTests {
    @Test func approvingAPlanCanSwitchTheMode() async throws {
        let h = try await EngineHarness(scripts: ["claude": .fixture("claude/plan")])
        defer { h.cleanup() }
        let events = await h.subscribe()
        defer { events.cancel() }
        let id = try await h.start(prompt: "Plan it", mode: .plan)
        #expect(await eventually { await h.pendingDecisions().count == 2 })
        let plans = await h.pendingDecisions()
        let (first, second) = (plans[0], plans[1])
        #expect(first.toolName == ApprovalBroker.planTool)
        #expect(first.plan == "1. Add the test\n2. Make it pass")
        #expect(first.ruleReason == ApprovalBroker.planReason)
        #expect(first.headline == "demo · Claude wants to start on its plan")
        #expect(!first.detailTruncated)
        // The second plan carries permissions no card shows: it can only be denied.
        #expect(second.detailTruncated)
        #expect(await h.engine.handle(.decide(id: second.id, verdict: .allow, message: nil, switchMode: .acceptEdits))
            == [.error(HostEngine.denyOnlyError), .event(seq: await h.engine.lastSeq, .decisionResolved(second))])
        #expect(await h.engine.handle(.decide(id: first.id, verdict: .allow, message: nil, switchMode: .acceptEdits)) == [])
        // The allow, then set_permission_mode acceptEdits; the session follows.
        #expect(try h.session(id)?.permissionMode == .acceptEdits)
        #expect(await events.waitFor { $0.contains { $0.updatedSession?.permissionMode == .acceptEdits } })
        #expect(await h.engine.handle(.decide(id: second.id, verdict: .deny, message: "Keep planning")) == [])
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        let modes = h.transport?.written.filter { $0["request"]?["subtype"] == "set_permission_mode" } ?? []
        #expect(modes.map { $0["request"]?["mode"] } == ["acceptEdits"])
    }

    @Test func aPlanIsNeverApprovedIntoBypassOrByThePhone() async throws {
        let rig = try await ApprovalRig(mode: .plan)
        defer { rig.finish() }
        let plan = try await rig.ask(Asked.plan())
        #expect(plan.plan == "1. Add the test\n2. Make it pass" && plan.detail == plan.plan)
        #expect(await eventually { rig.h.poster.posted == ["demo · ExitPlanMode needs you"] })
        // The phone may deny a plan, never approve it.
        let hash = PhoneToken.commandHash(of: plan.detail)
        #expect(await rig.engine.decideFromPhone(id: plan.id, verdict: .allow, commandHash: hash) == .notApprovable)
        // Bypass is not this path's to give: the plan is approved, the mode stays.
        #expect(await rig.decide(plan, .allow, switchMode: .bypass) == [])
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(try rig.h.session(rig.id)?.permissionMode == .plan)
        // Without a switch nothing about the session's mode changes either.
        let next = try await rig.ask(Asked.plan(id: "p2"))
        #expect(await rig.decide(next, .allow, scope: .session) == [.error(HostEngine.onceOnlyNotice)])
        #expect(rig.stub.calls.answers.last == .allow(scope: .once, switchMode: nil))
        #expect(try rig.h.session(rig.id)?.permissionMode == .plan)
        #expect(rig.stub.calls.applied.isEmpty)
        // The plan is allowed first; then the agent is asked for the mode. A switch it does
        // not take leaves the session's mode as it was, and says so in the conversation.
        let refusedSwitch = try await rig.ask(Asked.plan(id: "p3"))
        rig.stub.applyFailure = .timedOut("set_permission_mode")
        #expect(await rig.decide(refusedSwitch, .allow, switchMode: .acceptEdits) == [])
        #expect(rig.stub.calls.answers.last == .allow(scope: .once, switchMode: nil))
        #expect(try rig.stored(refusedSwitch).status == .allowed)
        #expect(try rig.h.session(rig.id)?.permissionMode == .plan)
        #expect(await rig.h.timelineItems(rig.id).map(\.kind) == [.notice(text: HostEngine.modeSwitchFailedNotice)])
        #expect(rig.lines.contains("did not switch its mode (timed out)"))
        // Once the agent took it, the session's mode moves.
        rig.stub.applyFailure = nil
        let third = try await rig.ask(Asked.plan(id: "p4"))
        #expect(await rig.decide(third, .allow, switchMode: .rules) == [])
        #expect(rig.stub.calls.answers.last == .allow(scope: .once, switchMode: nil))
        #expect(rig.stub.calls.applied == [.mode(.rules)])
        #expect(try rig.h.session(rig.id)?.permissionMode == .rules)
        // The same mode again is no change.
        let fourth = try await rig.ask(Asked.plan(id: "p5"))
        #expect(await rig.decide(fourth, .allow, switchMode: .rules) == [])
        #expect(rig.stub.calls.applied == [.mode(.rules), .mode(.rules)])
        #expect(try rig.h.session(rig.id)?.permissionMode == .rules)
        // A mode the store cannot keep is logged; the plan stays approved.
        let unstored = try await rig.ask(Asked.plan(id: "p6"))
        try rig.h.breakUpdates("sessions")
        try rig.h.breakTable("sessions")
        #expect(await rig.decide(unstored, .allow, switchMode: .acceptEdits) == [])
        #expect(try rig.stored(unstored).status == .allowed)
        #expect(rig.lines.contains("storing the mode of session"))
        #expect(try rig.h.session(rig.id)?.permissionMode == .rules)
    }

    @Test func denyingAPlanSendsTheUsersNoteAndAPlanCutShortCanOnlyBeDenied() async throws {
        let rig = try await ApprovalRig(mode: .plan)
        defer { rig.finish() }
        let plan = try await rig.ask(Asked.plan())
        #expect(await rig.decide(plan, .deny, message: "Keep planning: cover the migration") == [])
        #expect(rig.stub.calls.answers == [.deny(message: "Keep planning: cover the migration")])
        #expect(try rig.stored(plan).reason == "Keep planning: cover the migration")
        let long = try await rig.ask(Asked.plan(String(repeating: "step ", count: 5_000), id: "p2"))
        #expect(long.detailTruncated)
        #expect(await rig.decide(long, .allow) == rig.refused(long, HostEngine.denyOnlyError))
        let unreadable = try await rig.ask(Asked.plan(id: "p3", readable: false))
        #expect(await rig.decide(unreadable, .allow) == rig.refused(unreadable, HostEngine.denyOnlyError))
        #expect(rig.stub.calls.answers.count == 1)
    }
}
