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
    /// - linked, but the host no longer lists the session: `.needsYou` (work ran; the user
    ///   says what came of it);
    /// - the session seems stuck on a screen the host does not recognise (`needsTerminal`): `.needsYou`;
    /// - working: `.running`;
    /// - waiting on the user, idle (its turn ended and it waits for the next prompt), or
    ///   interrupted (it waits to be resumed): `.needsYou`;
    /// - done or errored with unreviewed changes: `.needsYou`, the review is the user's;
    /// - done without them: `.finished`; errored without them: `.failed`;
    /// - a status this version does not know: nothing.
    static func derived(step: GoalStep, session: SessionInfo?, unreviewedChanges: Int, proposalOpen: Bool) -> DerivedStatus? {
        guard step.sessionId != nil else { return proposalOpen ? .proposed : nil }
        guard let session else { return .needsYou }
        if session.needsTerminal == true { return .needsYou }
        let waiting = unreviewedChanges > 0
        switch session.status {
        case .working: return .running
        case .waitingOnMe, .idle, .interrupted: return .needsYou
        case .done: return waiting ? .needsYou : .finished
        case .errored: return waiting ? .needsYou : .failed
        case .unknown: return nil
        }
    }

    /// Done for the plan: marked done or skipped by the user, or `.finished`, which only a
    /// session that really ended (`.done`) with nothing left to review derives.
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
