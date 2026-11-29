import Foundation
import MCProtocol

/// Rewinding files or the conversation to one of the user's messages, forking from it, and
/// stopping a background task (spec §8 panels). A rewind is tied to its message: one at a
/// time, its yes only after the dry run's preview (files) or the question (conversation),
/// and dropped once the conversation moves on from the state it was asked against.
extension AppModel {
    static let staleRewindMessage = "The conversation moved on: ask again to rewind."
    static let busyRewindMessage = "Rewinding waits until the agent finishes its step."
    static let owedRewindMessage = "Waiting for the agent's answer to the last rewind."
    /// How long an unanswered dry run blocks the next one when nothing else settles it.
    static let owedDryRunWindow: TimeInterval = 120

    // MARK: Asking

    /// "Rewind files to here": a dry run first; its preview asks for the real one. Refused
    /// while a turn runs, and while any dry run of the session is still owed an answer (even
    /// one cancelled or timed out), so a late preview can never be taken for this message.
    public func rewindFiles(to itemId: String, sessionId: String) {
        guard connection == .connected, !isEcho(itemId, in: sessionId), let session = liveSession(sessionId) else { return }
        let base = rewindBaseline(of: session)
        guard !Self.isWorking(session) else {
            showToast(.info, Self.busyRewindMessage)
            return
        }
        guard owedDryRuns[sessionId] == nil else {
            showToast(.info, Self.owedRewindMessage)
            return
        }
        owedDryRuns[sessionId] = clock()
        rewind = RewindRequest(
            kind: .files, sessionId: sessionId, itemId: itemId, excerpt: excerpt(of: itemId, in: sessionId),
            phase: .checking(since: clock()), baseline: base)
        let requestId = UUID()
        dryRunRequests[sessionId] = requestId
        sendCommand(.rewindFiles(itemId: itemId, dryRun: true), sessionId: sessionId, requestId: requestId)
    }

    /// "Rewind conversation to here": asks first ("Everything after it is forgotten").
    /// Refused while a turn runs or a dry run waits.
    public func rewindConversation(to itemId: String, sessionId: String) {
        guard connection == .connected, rewind?.isChecking != true, !isEcho(itemId, in: sessionId),
              let session = liveSession(sessionId) else { return }
        let base = rewindBaseline(of: session)
        guard !Self.isWorking(session) else {
            showToast(.info, Self.busyRewindMessage)
            return
        }
        rewind = RewindRequest(
            kind: .conversation, sessionId: sessionId, itemId: itemId, excerpt: excerpt(of: itemId, in: sessionId),
            phase: .confirming, baseline: base)
    }

    /// The yes: only to a preview or a question still about the conversation as it is now,
    /// on a live link; a conversation rewind never while a turn runs.
    public func confirmRewind() {
        guard let request = rewind, request.canConfirm else { return }
        rewind = nil
        // The baseline holds the status, so a conversation asked while idle is still idle here;
        // its turn is checked again all the same.
        guard connection == .connected, let session = liveSession(request.sessionId),
              rewindBaseline(of: session) == request.baseline,
              request.kind == .files || !Self.isWorking(session) else { return }
        switch request.kind {
        case .files:
            sendCommand(.rewindFiles(itemId: request.itemId, dryRun: false), sessionId: request.sessionId)
        case .conversation:
            sendCommand(.rewindConversation(itemId: request.itemId), sessionId: request.sessionId)
        }
    }

    public func cancelRewind() {
        rewind = nil
    }

    /// "Fork from here": a new conversation that starts as this one did up to that message.
    public func fork(from itemId: String, sessionId: String) {
        guard connection == .connected, !isEcho(itemId, in: sessionId), liveSession(sessionId) != nil else { return }
        sendCommand(.fork(itemId: itemId), sessionId: sessionId)
    }

    /// Background work's Stop on one task the session reports, not in a terminal. The Agents
    /// view shows it as stopping until the host answers; a second Stop while one is awaited
    /// sends nothing.
    public func stopBackgroundTask(_ taskId: String, sessionId: String) {
        guard connection == .connected, let session = liveSession(sessionId), session.drive != .terminal,
              session.backgroundTasks?.contains(where: { $0.id == taskId }) == true,
              !agentsView.isAwaiting(taskId, in: sessionId) else { return }
        let requestId = UUID()
        agentsView = agentsView.stopping(taskId, in: sessionId, requestId: requestId, at: clock())
        sendCommand(.stopTask(id: taskId), sessionId: sessionId, requestId: requestId)
    }

    // MARK: State

    /// `itemId` is an echo: the agent has not got the message yet, so nothing can go back to it.
    func isEcho(_ itemId: String, in sessionId: String) -> Bool {
        timelines[sessionId]?.isLocal(itemId) == true
    }

    /// The live session's status and its conversation's newest row and row count.
    func rewindBaseline(of session: SessionInfo) -> RewindRequest.Baseline {
        let store = timelines[session.id]
        return RewindRequest.Baseline(status: session.status, lastItemId: store?.lastId, rowCount: store?.rowCount ?? 0)
    }

    /// The start of the user message `itemId`, sanitized; empty when it is not held.
    func excerpt(of itemId: String, in sessionId: String) -> String {
        for row in timelines[sessionId]?.rows ?? [] {
            if case .user(itemId, _, let text) = row {
                return CardText.plain(text, maxLength: RewindRequest.excerptLength)
            }
        }
        return ""
    }

    /// A dry run's answer for `sessionId` settles the one it owes (one at most). It is taken
    /// only when one was owed and the shown request is that session's files rewind, still
    /// checking; the question is then about the conversation as it is at this moment. An
    /// answer that names another request (`requestId`) settles nothing; one that names none
    /// (an older host) is taken as before.
    func applyRewindPreview(sessionId: String, _ preview: RewindRequest.Preview, requestId: UUID? = nil) {
        guard requestId == nil || requestId == dryRunRequests[sessionId] else { return }
        dryRunRequests[sessionId] = nil
        guard owedDryRuns.removeValue(forKey: sessionId) != nil, let request = rewind, request.kind == .files, request.sessionId == sessionId, request.isChecking,
              let session = liveSession(sessionId) else { return }
        rewind = request.with(phase: .preview(preview), baseline: rewindBaseline(of: session))
    }

    /// A preview or a question the conversation has moved past (its status, its newest row
    /// or its row count changed) is dropped, and says so.
    func dropStaleRewind() {
        guard let request = rewind, request.canConfirm,
              liveSession(request.sessionId).map(rewindBaseline(of:)) != request.baseline else { return }
        rewind = nil
        showToast(.info, Self.staleRewindMessage)
    }

    /// `sessionId`'s dry run, if one is checking, ends without a preview.
    func failRewind(of sessionId: String, _ message: String) {
        guard let request = rewind, request.sessionId == sessionId, case .checking = request.phase else { return }
        rewind = request.with(phase: .failed(message))
    }

    /// A dry run asked before `cutoff` (any, when nil) ends without a preview.
    func failRewind(askedBefore cutoff: Date?, _ message: String) {
        guard let request = rewind, case .checking(let since) = request.phase, cutoff.map({ since <= $0 }) ?? true
        else { return }
        rewind = request.with(phase: .failed(message))
    }
}
