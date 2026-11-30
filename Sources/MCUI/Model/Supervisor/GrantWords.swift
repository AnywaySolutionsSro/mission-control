import Foundation
import MCProtocol

/// The plain words a grant is shown in: the chip, the sheet and the activity list. Every value
/// that comes from the host and is shown (a project's name, a goal's title) is sanitized here.
public enum GrantWords {
    /// "octopod": the project folder's name, one clean line.
    public static func project(_ path: String) -> String {
        InertActionModel.fact(URL(fileURLWithPath: path).lastPathComponent)
    }

    /// What the grant lets the Supervisor do, exactly: "start 3 plan sessions in octopod, in
    /// worktrees". The sessions a message or control grant covers are, with a goal, those started
    /// from briefs of that goal's steps; without one, those a grant started. `goal` is the goal's
    /// title as shown (nil: none, or "a goal" when `hasGoal` and it is not known here).
    public static func scope(
        _ scope: SupervisorGrant.Scope, uses: Int = 0, project path: String, goal: String? = nil, hasGoal: Bool = false
    ) -> String {
        let place = " in " + project(path)
        let goalName = goal.map { "goal “" + $0 + "”" } ?? "a goal"
        let own = hasGoal || goal != nil ? "the sessions started for \(goalName)" : "the sessions a grant started"
        switch scope {
        case .startSessions(let max, let modes, let worktreeOnly):
            let left = Swift.max(max - uses, 0)
            let named = modes.map(\.rawValue).sorted().joined(separator: " or ")
            let noun = left == 1 ? "session" : "sessions"
            let forGoal = hasGoal || goal != nil ? " for \(goalName)" : ""
            return "start \(left) \(named) \(noun)" + forGoal + place + (worktreeOnly ? ", in worktrees" : "")
        case .messageOwnSessions(let maxPerHour):
            return "message \(own)\(place), up to \(maxPerHour) an hour"
        case .controlOwnSessions:
            return "interrupt or compact \(own)" + place
        }
    }

    /// A grant's scope, with its goal's title from `title` (nil when unknown here).
    public static func scope(of grant: SupervisorGrant, title: (UUID?) -> String?) -> String {
        scope(grant.scope, uses: grant.uses, project: grant.projectPath, goal: title(grant.goalId), hasGoal: grant.goalId != nil)
    }

    /// "1 h 42 m", "12 m", or "under a minute".
    public static func timeLeft(until end: Date, now: Date) -> String {
        let minutes = Int(end.timeIntervalSince(now) / 60)
        guard minutes > 0 else { return "under a minute" }
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) m" : "\(minutes) m"
    }

    /// The chip: one grant in full, several counted, each with the time the soonest has left.
    public static func chip(_ live: [SupervisorGrant], now: Date, title: (UUID?) -> String? = { _ in nil }) -> String? {
        guard let first = live.min(by: { $0.expiresAt < $1.expiresAt }) else { return nil }
        let left = timeLeft(until: first.expiresAt, now: now)
        guard live.count == 1 else { return "Supervisor has \(live.count) grants · \(left)" }
        return "Supervisor may " + scope(of: first, title: title) + " · " + left
    }

    /// What a use did, in a word.
    public static func outcome(_ outcome: GrantActivity.Outcome?) -> String? {
        switch outcome {
        case .started: "started a session"
        case .sent: "sent a message"
        case .interrupted: "interrupted a session"
        case .compacted: "compacted a session"
        case .refused: "refused by the Studio"
        case .unknown: "did something this version can't name"
        case nil: nil
        }
    }

    /// An activity row's verb.
    public static func kind(_ kind: GrantActivity.Kind) -> String {
        switch kind {
        case .given: "Given"
        case .used: "Used"
        case .revoked: "Revoked"
        case .expired: "Expired"
        case .unknown: "Changed"
        }
    }

    /// What a grant can never do, said on the sheet.
    public static let never =
        "It never approves a tool, answers a question or a trust dialog, reviews a hook, sends a / command or an @ mention, "
            + "or touches git, other projects or your own sessions."
}
