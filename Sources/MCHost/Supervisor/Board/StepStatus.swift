import Foundation
import MCProtocol

/// A step's status as the host derives it, and the plan's next step (spec §8.3, AR14).
///
/// The model has no say in either: the derived status comes from the linked session's real
/// state and its unreviewed changes, and only the user sets `todo`, `done` or `skipped`
/// (`BoardStore.setManual`). A board the model could mark "done" would drift from the truth.
enum StepStatus {
    /// What the step's session says about it:
    /// - no session linked: `.proposed` while a brief for it is an open card, else nothing;
    /// - working: `.running`;
    /// - waiting on the user, or interrupted (it waits to be resumed): `.needsYou`;
    /// - idle, done or errored with unreviewed changes: `.needsYou`, the review is the user's;
    /// - idle or done without them: `.finished`; errored without them: `.failed`;
    /// - a session the host no longer lists: `.needsYou` while changes wait, else nothing;
    /// - a status this version does not know: nothing.
    static func derived(step: GoalStep, session: SessionStatus?, unreviewedChanges: Int, proposalOpen: Bool) -> DerivedStatus? {
        guard step.sessionId != nil else { return proposalOpen ? .proposed : nil }
        let waiting = unreviewedChanges > 0
        switch session {
        case nil: return waiting ? .needsYou : nil
        case .working?: return .running
        case .waitingOnMe?, .interrupted?: return .needsYou
        case .idle?, .done?: return waiting ? .needsYou : .finished
        case .errored?: return waiting ? .needsYou : .failed
        case .unknown?: return nil
        }
    }

    /// Done for the plan: marked done or skipped by the user, or finished by its session.
    static func isDone(_ step: GoalStep) -> Bool {
        step.manual != .todo || step.derived == .finished
    }

    /// The first step, by `order`, that is still to do, has no work in flight (running,
    /// waiting on the user, or finished), and whose dependencies are all done. A dependency
    /// the plan does not hold is never done.
    static func next(in plan: [GoalStep]) -> GoalStep? {
        let done = Set(plan.filter(isDone).map(\.id))
        let inFlight: Set<DerivedStatus> = [.running, .needsYou, .finished]
        return plan.sorted { $0.order < $1.order }.first { step in
            step.manual == .todo && !(step.derived.map(inFlight.contains) ?? false) && step.dependsOn.allSatisfy(done.contains)
        }
    }
}
