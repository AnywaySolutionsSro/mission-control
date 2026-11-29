import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A step's status as the host derives it from its session, and the plan's next step. The
/// model has no say in either.
@Suite struct StepStatusTests {
    static let goal = UUID(uuidString: "00000000-0000-0000-0000-0000000000B0")!

    static func step(
        _ title: String, _ index: Int = 0, manual: ManualStatus = .todo, session: String? = nil,
        derived: DerivedStatus? = nil, after: [UUID] = []
    ) -> GoalStep {
        GoalStep(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!, goalId: goal, order: index,
            title: title, note: nil, workflow: .implement, dependsOn: after, manual: manual, sessionId: session, derived: derived)
    }

    let s = Self.step("Adapter", session: "s-1")
    let unlinked = Self.step("Adapter")

    @Test func aLinkedRunningSessionMakesTheStepRunning() {
        #expect(StepStatus.derived(step: s, session: .working, unreviewedChanges: 0, proposalOpen: false) == .running)
        #expect(StepStatus.derived(step: s, session: .working, unreviewedChanges: 4, proposalOpen: true) == .running)
    }

    @Test func aSessionWaitingOnTheUserMakesTheStepNeedYou() {
        #expect(StepStatus.derived(step: s, session: .waitingOnMe, unreviewedChanges: 0, proposalOpen: false) == .needsYou)
        // An interrupted session waits for the user to resume it.
        #expect(StepStatus.derived(step: s, session: .interrupted, unreviewedChanges: 0, proposalOpen: false) == .needsYou)
    }

    @Test func anEndedSessionWithUnreviewedChangesNeedsYou() {
        for ended in [SessionStatus.done, .idle] {
            #expect(StepStatus.derived(step: s, session: ended, unreviewedChanges: 3, proposalOpen: false) == .needsYou)
            #expect(StepStatus.derived(step: s, session: ended, unreviewedChanges: 0, proposalOpen: false) == .finished)
            #expect(StepStatus.derived(step: s, session: ended, unreviewedChanges: -2, proposalOpen: false) == .finished)
        }
    }

    @Test func aFailedSessionFailsTheStep() {
        #expect(StepStatus.derived(step: s, session: .errored, unreviewedChanges: 0, proposalOpen: false) == .failed)
        #expect(StepStatus.derived(step: s, session: .errored, unreviewedChanges: 2, proposalOpen: false) == .needsYou)
    }

    @Test func aStatusThisVersionDoesNotKnowDerivesNothing() {
        #expect(StepStatus.derived(step: s, session: .unknown, unreviewedChanges: 5, proposalOpen: true) == nil)
    }

    @Test func aLinkedSessionTheHostNoLongerListsDerivesOnlyUnreviewedWork() {
        #expect(StepStatus.derived(step: s, session: nil, unreviewedChanges: 0, proposalOpen: true) == nil)
        #expect(StepStatus.derived(step: s, session: nil, unreviewedChanges: 1, proposalOpen: false) == .needsYou)
    }

    @Test func anUnlinkedStepIsProposedOnlyWhileItsBriefIsOpen() {
        #expect(StepStatus.derived(step: unlinked, session: nil, unreviewedChanges: 0, proposalOpen: true) == .proposed)
        #expect(StepStatus.derived(step: unlinked, session: nil, unreviewedChanges: 0, proposalOpen: false) == nil)
        // A session status means nothing for a step no session was started for.
        #expect(StepStatus.derived(step: unlinked, session: .working, unreviewedChanges: 9, proposalOpen: false) == nil)
    }

    // MARK: - Next

    @Test func nextIsTheFirstStepWhoseDependenciesAreDone() {
        let probe = Self.step("Probe", 0, manual: .done)
        let adapter = Self.step("MCP adapter", 1, session: "s-1", derived: .running, after: [probe.id])
        let review = Self.step("Review step 2", 2, after: [adapter.id])
        let brain = Self.step("SessionBrain", 3, after: [probe.id])
        let plan = [probe, adapter, review, brain]
        #expect(StepStatus.next(in: plan)?.title == "SessionBrain")
    }

    @Test func skippedAndFinishedStepsCountAsDone() {
        let skipped = Self.step("Probe", 0, manual: .skipped)
        let finished = Self.step("Adapter", 1, session: "s-1", derived: .finished)
        let last = Self.step("Ship", 2, after: [skipped.id, finished.id])
        #expect(StepStatus.next(in: [skipped, finished, last])?.title == "Ship")
        #expect(StepStatus.isDone(skipped) && StepStatus.isDone(finished) && !StepStatus.isDone(last))
    }

    @Test func aStepWithWorkInFlightIsNotNext() {
        for derived in [DerivedStatus.running, .needsYou, .finished] {
            let busy = Self.step("Busy", 0, session: "s-1", derived: derived)
            #expect(StepStatus.next(in: [busy, Self.step("Free", 1)])?.title == "Free")
        }
        // A proposed or failed step can still be started.
        for derived in [DerivedStatus.proposed, .failed] {
            #expect(StepStatus.next(in: [Self.step("Again", 0, derived: derived)])?.title == "Again")
        }
    }

    @Test func aDependencyThePlanDoesNotHoldIsNeverDone() {
        let orphan = Self.step("Orphan", 0, after: [UUID()])
        #expect(StepStatus.next(in: [orphan]) == nil)
    }

    @Test func aPlanWithEverythingDoneHasNoNext() {
        #expect(StepStatus.next(in: []) == nil)
        #expect(StepStatus.next(in: [Self.step("A", 0, manual: .done), Self.step("B", 1, manual: .skipped)]) == nil)
    }

    @Test func nextFollowsTheStepsOrderNotTheArrays() {
        let second = Self.step("Second", 1)
        let first = Self.step("First", 0)
        #expect(StepStatus.next(in: [second, first])?.title == "First")
    }
}
