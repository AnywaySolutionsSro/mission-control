import Foundation
import MCProtocol

/// The host's errors. A current host sends `ServerMessage.failure`: each handler acts only on
/// an error answering its own request (`HostErrorSubject.request`) for its own session, path
/// or item, and the text is only shown. A host that predates it sends `ServerMessage.error`
/// with text only; then, and only then, the handlers guess the target from the text.
extension AppModel {
    /// A structured error: routed by its subject and code.
    func applyHostError(_ error: HostError) {
        let subject = error.subject ?? HostErrorSubject()
        // Text the host wants Touch ID for: signed and sent again, or the chip says why.
        if proveText(error, subject: subject) { return }
        // Not a failure yet: the return is sent again with a proof.
        if error.code == .presenceRequired, subject.answers(RequestName.returnFromTerminal),
           let sessionId = subject.sessionId, proveReturn(of: sessionId) {
            return
        }
        // Not a failure either: the input would wake a wide-mode session, and is sent again once signed.
        if error.code == .presenceRequired, proveWake(subject) { return }
        agents.requestFailed(subject)
        commandsFailed(subject)
        if subject.answers(RequestName.sendText), let sessionId = subject.sessionId,
           let clientId = subject.itemId.flatMap(UUID.init(uuidString:)) {
            if error.code == .outcomeUnknown {
                messageMayNotHaveBeenSent(clientId, in: sessionId)
            } else {
                messageNotConfirmed(clientId, in: sessionId)
            }
        }
        if subject.answers(RequestName.runCommand), subject.itemId == SessionCommand.Name.stopTask.rawValue,
           let sessionId = subject.sessionId {
            // The refusal stays on the task's row; the toast below says it too.
            // A host that names the request settles that stop; an older one settles the oldest.
            agentStopAnswered(
                in: sessionId, requestId: subject.requestId, refusal: CardText.plain(error.message, maxLength: Limits.toast))
        }
        if subject.answers(RequestName.interrupt), let sessionId = subject.sessionId {
            // Nothing was interrupted: the toast that said it was sent is replaced by why.
            return showToast(.error, interruptRefused(sessionId, CardText.plain(error.message, maxLength: Limits.toast)))
        }
        if subject.answers(RequestName.retryLingeringCheck, RequestName.skipLingeringCheck) {
            // Refused: the banner's buttons are free again.
            lingering.deciding = false
        }
        if subject.answers(RequestName.setSessionMode), let sessionId = subject.sessionId {
            revertModeChange(of: sessionId)
        }
        if subject.answers(RequestName.searchFiles), let id = subject.itemId.flatMap(UUID.init(uuidString:)) {
            endMentionSearch(id)
        }
        if subject.answers(RequestName.sendSupervisorMessage) {
            supervisorPanel.noteError()
            threadStreams.settle(ThreadMessage.globalThread)
        }
        if subject.answers("sendThreadMessage"), let path = subject.path {
            // The message was refused: no turn of this client's runs there.
            threadStreams.settle(path)
        }
        if subject.answers(RequestName.runHookTest), let id = subject.itemId.flatMap(UUID.init(uuidString:)) {
            supervisorPanel.noteHookTestFailed(id)
        }
        if subject.answers(RequestName.recordProposalControl), let id = subject.itemId.flatMap(UUID.init(uuidString:)) {
            // Claimed by another client, or refused: the card follows the host's record again.
            controlClaimFailed(id, CardText.plain(error.message, maxLength: Limits.toast))
        }
        proposalRefused(subject, message: error.message)
        boardEditRefused(subject)
        if subject.answers(RequestName.giveGrant) { grantRefused() }
        // A start or a trust check New session waits for: the panel says it; no toast as well.
        if subject.answers(RequestName.startSession, RequestName.resumeConversation), startFailed(error) { return }
        if folderTrustFailed(subject, error.message) { return }
        if subject.answers(RequestName.setMcpServersOff) {
            // The switches show the host's set again; an open sheet says why, else a toast.
            mcpOff.refused()
            if mcp.sheet != nil { return mcpOffFailed(subject, CardText.plain(error.message, maxLength: Limits.toast)) }
        }
        if let request = subject.request, Self.mcpRequests.contains(request) {
            // The sheet says it; no toast as well.
            return mcp.failed(request, CardText.plain(error.message, maxLength: Limits.toast))
        }
        proposedReplyRefused(subject)
        memoryRequestRefused(subject)
        if subject.answers(RequestName.addSupervisorNote) {
            projectPage?.noteSaveFailed(path: subject.path)
        }
        if subject.request == nil, error.code == .failed, let path = subject.path {
            // A project's supervisor run that failed after its request was answered.
            projectPage?.noteRunFailure(path: path, error.message)
            threadStreams.settle(path)
        }
        if subject.answers(RequestName.addProjectSource, RequestName.removeProjectSource), let path = subject.path,
           projectSources.noteFailure(path: path, removal: subject.answers(RequestName.removeProjectSource), error.message) {
            return flushQueuedProjectAdd()
        }
        if subject.answers(RequestName.fetchProjectLogo), let path = subject.path {
            logos.noteFailure(of: path)
            // A project without a logo is not worth a toast.
            guard error.code != .notFound else { return }
        }
        // Timeline errors never become toasts: the session view shows the state.
        if subject.answers(RequestName.watchTimeline, RequestName.unwatchTimeline) {
            return applyTimelineError(sessionId: subject.sessionId, error.message)
        }
        guard !isQuiet(error) else { return }
        // A decision that was applied, but more narrowly than asked ("this time only").
        let notice = subject.answers(RequestName.decide) && error.code == .unsupported
        showToast(notice ? .info : .error, CardText.plain(error.message, maxLength: Limits.toast))
    }

    /// An older host's error, which names no request: every handler that may be waiting
    /// matches it by its text.
    func applyLegacyError(_ text: String) {
        agents.requestFailed()
        commandsFailed()
        endMentionSearch()
        revertModeChanges(namedIn: text)
        supervisorPanel.noteError()
        supervisorPanel.noteHookTestsFailed()
        housekeepingRequestFailed()
        lingering.deciding = false
        grantRefused()
        projectPage?.noteSaveFailed(path: nil)
        guard !projectSources.noteError(text) else { return flushQueuedProjectAdd() }
        // A logo that is gone is not worth a toast; its place in the batch is freed.
        guard !logos.noteError(text) else { return }
        guard !applyTimelineError(text), !isQuietError(text) else { return }
        showToast(.error, CardText.plain(text, maxLength: Limits.toast))
    }

    /// "Couldn't interrupt atelier-a11c: no turn is running".
    func interruptRefused(_ sessionId: String, _ reason: String) -> String {
        let name = sessions.first { $0.id == sessionId }.map { SessionRowModel($0).name } ?? "the session"
        return "Couldn't interrupt " + name + ": " + reason
    }
}
