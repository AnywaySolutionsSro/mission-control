import Foundation
import MCProtocol

/// Which attention kinds reach the phone. A config without `kinds` pushes the defaults
/// (approvals, questions, errors and login); unknown names in it are ignored.
extension NtfyConfig {
    public var pushKinds: Set<AttentionKind> {
        kinds.map(AttentionKind.kinds(named:)) ?? Self.defaultPushKinds
    }

    public static var defaultPushKinds: Set<AttentionKind> {
        Set(AttentionKind.allCases.filter(\.pushesByDefault))
    }

    public func pushes(_ kind: AttentionKind) -> Bool {
        pushKinds.contains(kind)
    }

    /// The same config pushing exactly `pushKinds` (stored in a stable order).
    public func with(pushKinds: Set<AttentionKind>) -> NtfyConfig {
        var copy = self
        copy.kinds = AttentionKind.allCases.filter(pushKinds.contains).map(\.rawValue)
        return copy
    }
}

extension NtfyNotifier {
    /// Pushes `headline` when `kind` is one the user wants on the phone.
    public func notify(_ kind: AttentionKind, headline: String) async {
        guard config.pushes(kind) else { return }
        await notify(headline: headline)
    }
}

/// The phone push for each kind: "<project> …", never anything the agent wrote.
public enum AttentionPush {
    /// `StopFailure`'s documented `error` values that mean the login expired or was refused.
    static let loginErrors: Set<String> = ["authentication_failed", "oauth_org_not_allowed"]
    /// Values that mean a usage, rate or billing limit stopped the turn.
    static let limitErrors: Set<String> = ["rate_limit", "billing_error", "account_on_hold"]

    /// The kind a `StopFailure` with this `error` value stands for.
    public static func kind(forStopError error: String?) -> AttentionKind {
        guard let error else { return .errored }
        if loginErrors.contains(error) { return .loginRequired }
        if limitErrors.contains(error) { return .limitReached }
        return .errored
    }

    /// The push for a session whose agent crashed (kind `errored`).
    public static func crashedHeadline(project: String) -> String {
        project + "'s agent crashed · resume it in the app"
    }

    /// The push for sessions the Studio paused (kind `errored`): one for the whole Studio,
    /// so it names no project.
    public static func pausedHeadline(_ reason: SessionPause) -> String {
        switch reason {
        case .diskFull: "The Studio's disk is full · sessions are paused"
        case .unknown: "The Studio can't save a session's record · it is paused"
        }
    }

    /// The headline for a kind other than `approval` (which names the tool, see `Headline`).
    public static func headline(_ kind: AttentionKind, project: String) -> String {
        switch kind {
        case .approval, .question: project + " needs you"
        case .errored: project + " stopped with an error"
        case .loginRequired: project + " needs you to log in"
        case .limitReached: project + " hit a usage limit"
        case .needsTerminal: project + " needs its terminal"
        case .finished: project + " finished its turn"
        case .stuck: project + " seems stuck"
        }
    }
}

/// Lets the host's non-approval pushes through at most once per session and kind in two
/// minutes. Approvals are never coalesced: each one is a separate decision.
struct PushGate {
    private var coalescer = AttentionCoalescer()

    mutating func admit(_ kind: AttentionKind, sessionId: String, at now: Date) -> Bool {
        kind == .approval || coalescer.admit(sessionId: sessionId, kind: kind, at: now)
    }
}
