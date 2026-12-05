import Foundation
import MCProtocol

/// What a supervisor proposal's card offers (W4-FIX bug 1). A proposal starts at most one
/// session, ever: the host records it, so the card stays started on every client, after
/// reopening the page and after a restart.
public enum ProposalStartState: Equatable, Sendable {
    /// Never started: "Start session".
    case startable
    /// Started from this page; the host's record has not arrived (or the host predates it).
    case starting
    /// Its session is still running: "Session started · Open session".
    case running(sessionId: String)
    /// Its session is gone: "Session ended".
    case ended
    /// The user dismissed it: "Dismissed", never startable.
    case dismissed
}

extension AppModel {
    /// The state of an idea card's or a thread proposal's Start session.
    public func startState(_ target: StartTarget) -> ProposalStartState {
        guard let page = projectPage else { return .startable }
        if let start = page.hostStart(target) {
            if start.dismissed == true { return .dismissed }
            return sessions.contains { $0.id == start.sessionId } ? .running(sessionId: start.sessionId) : .ended
        }
        return page.started.contains(target) ? .starting : .startable
    }

    /// "Dismiss" on a thread's proposal card: the host records it, and the card collapses.
    public func dismissProposal(_ messageId: UUID) {
        guard connection == .connected, let page = projectPage else { return }
        onSend(.dismissProposal(messageId: messageId, projectPath: page.projectPath))
    }

    /// "Open session" on a started proposal: its session, while it runs.
    public func openStartedSession(_ target: StartTarget) {
        guard case .running(let id) = startState(target) else { return }
        openLiveView(sessionId: id)
    }
}
