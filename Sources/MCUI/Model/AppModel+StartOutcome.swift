import Foundation
import MCProtocol

/// What follows a start or a resume sent from New session (CDX1). A host that answers starts
/// (`HostFeature.startOutcomes`) keeps the panel open, with its name, first prompt, choices and
/// highlighted conversation, until it answers: `sessionStarted` closes it and opens the session;
/// a failure stays in it, in the host's words, and nothing of a start that never began is
/// opened (so no **Resume** is offered for it). With an older host the panel closes at once, as
/// before, and the session opens when it is listed.
extension AppModel {
    static let startLinkLost = "The link to the Studio dropped before it answered. Look in Sessions before you start again."

    /// The panel waits for the host's answer to what it sends.
    var startsAwaitAnswer: Bool { hostFeatures.contains(.startOutcomes) }

    /// Opens a new session the user just started here (the host picks its id, so it is
    /// matched by project within `startOpenWindow`). A host that answers starts names the
    /// session in `sessionStarted` instead: one whose start fails is never opened.
    func openIfJustStarted(_ session: SessionInfo) {
        guard !startsAwaitAnswer else { return }
        openJustStarted(session.id, projectPath: session.projectPath)
    }

    func openJustStarted(_ sessionId: String, projectPath: String) {
        guard let awaiting = awaitingStart, awaiting.projectPath == projectPath else { return }
        awaitingStart = nil
        guard clock().timeIntervalSince(awaiting.since) <= Self.startOpenWindow else { return }
        selection.area = .sessions
        selection.sessionId = sessionId
        selection.projectPath = nil
    }

    /// The panel's start was sent: it waits, or (older host) closes now.
    func startSent() {
        newSessionStartFailure = nil
        if startsAwaitAnswer {
            newSessionStarting = true
        } else {
            newSessionPrompt = ""
            endComposing()
        }
    }

    /// `sessionStarted`: the panel that waited for it closes, and the session opens.
    func applySessionStarted(_ sessionId: String, projectPath: String) {
        if newSessionStarting, isComposingSession, newSessionProjectPath == projectPath {
            newSessionPrompt = ""
            endComposing()
        }
        openJustStarted(sessionId, projectPath: projectPath)
    }

    /// A start or resume was refused or failed. True when the panel waiting for it shows why
    /// (no toast then). A folder Codex does not trust is read again, and the panel goes back to
    /// its permissions, where the trust note offers what to do.
    func startFailed(_ error: HostError) -> Bool {
        let path = error.subject?.path
        if awaitingStart?.projectPath == path { awaitingStart = nil }
        guard newSessionStarting, isComposingSession, let path, newSessionProjectPath == path else { return false }
        newSessionStarting = false
        newSessionStartFailure = CardText.plain(error.message, maxLength: Limits.detail)
        if error.reason == .untrustedFolder {
            folderTrust[path] = nil
            ensureFolderTrust()
            goToNewSessionStep(.permissions)
        }
        return true
    }

    /// The person declined Touch ID for the start: nothing was sent, and the panel is as it was.
    func startDeclined() {
        newSessionStarting = false
        awaitingStart = nil
    }

    /// The link dropped: the panel no longer waits (the start may or may not have run), and
    /// what it knew of folder trust is read again once the link is back.
    func newSessionLinkLost() {
        folderTrust = [:]
        guard newSessionStarting else { return }
        newSessionStarting = false
        newSessionStartFailure = Self.startLinkLost
    }
}
