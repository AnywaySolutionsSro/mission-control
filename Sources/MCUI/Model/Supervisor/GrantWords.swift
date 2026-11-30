import Foundation
import MCProtocol

/// The plain words a grant is shown in: the chip, the sheet and the activity list. Every value
/// that comes from the host and is shown (a project's name, a goal's title) is sanitized here.
public enum GrantWords {
    /// "octopod": the project folder's name, one clean line.
    public static func project(_ path: String) -> String {
        InertActionModel.fact(URL(fileURLWithPath: path).lastPathComponent)
    }

    /// What the grant lets the Supervisor do, in the project: "start 3 plan sessions in octopod".
    public static func scope(_ scope: SupervisorGrant.Scope, uses: Int = 0, project path: String) -> String {
        let place = " in " + project(path)
        switch scope {
        case .startSessions(let max, let modes, let worktreeOnly):
            let left = Swift.max(max - uses, 0)
            let named = modes.map(\.rawValue).sorted().joined(separator: " or ")
            let noun = left == 1 ? "session" : "sessions"
            return "start \(left) \(named) \(noun)" + place + (worktreeOnly ? ", in worktrees" : "")
        case .messageOwnSessions(let maxPerHour):
            return "message its sessions\(place), up to \(maxPerHour) an hour"
        case .controlOwnSessions:
            return "interrupt or compact its sessions" + place
        }
    }

    /// "1 h 42 m", "12 m", or "under a minute".
    public static func timeLeft(until end: Date, now: Date) -> String {
        let minutes = Int(end.timeIntervalSince(now) / 60)
        guard minutes > 0 else { return "under a minute" }
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) m" : "\(minutes) m"
    }

    /// The chip: one grant in full, several counted, each with the time the soonest has left.
    public static func chip(_ live: [SupervisorGrant], now: Date) -> String? {
        guard let first = live.min(by: { $0.expiresAt < $1.expiresAt }) else { return nil }
        let left = timeLeft(until: first.expiresAt, now: now)
        guard live.count == 1 else { return "Supervisor has \(live.count) grants · \(left)" }
        return "Supervisor may " + scope(first.scope, uses: first.uses, project: first.projectPath) + " · " + left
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
        "It never approves a tool, answers a question or a trust dialog, reviews a hook, or touches git, other projects or your own sessions."
}
