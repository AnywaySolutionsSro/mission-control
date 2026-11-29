import Foundation
import MCProtocol

/// Phone pushes that are not "Approve from phone" buttons: attention a session asks for,
/// and the notices nothing switches off.
extension HostEngine {
    /// A phone push that is not attention a session asks for (a new device connected): no
    /// kind switches it off and nothing coalesces it.
    func notifyAlways(headline: String) {
        guard let notifier else { return }
        Task { await notifier.notify(headline: headline) }
    }

    /// The phone push for `kind` in `session`: "<project> …".
    func notify(_ kind: AttentionKind, session: SessionInfo) {
        let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
        notify(kind, sessionId: session.id, headline: AttentionPush.headline(kind, project: project))
    }

    func notify(_ kind: AttentionKind, sessionId: String, headline: String) {
        guard let notifier, pushGate.admit(kind, sessionId: sessionId, at: clock()) else { return }
        Task { await notifier.notify(kind, headline: headline) }
    }
}

extension Headline {
    /// The phone push for a question, a plan or a form: never its text (it passes through
    /// the ntfy server), nor which agent or server asks.
    static func questionNotification(project: String) -> String {
        TextSanitizer.plain(project + " · a question for you · answer in the app", maxLength: maxLength)
    }
}
