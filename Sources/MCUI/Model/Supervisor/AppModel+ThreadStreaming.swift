import Foundation
import MCProtocol

/// The Supervisor's answers as they are written (assistant spec §8.6), Stop and New
/// conversation, for the panel's thread (`ThreadMessage.globalThread`) and the open project's.
/// Only with a host that announces `HostFeature.supervisorStreaming`: an older host sends the
/// whole reply at the end and is never sent Stop or New conversation.
extension AppModel {
    /// Whether the Supervisor answers the user in `thread` now, visibly: a reply being drafted
    /// there, or a message this client sent and has no answer to yet. A summary, ideas, a
    /// briefing or a wake is not such a turn.
    public func isSupervisorAnswering(in thread: String) -> Bool {
        guard thread == ThreadMessage.globalThread || thread == projectPage?.projectPath else { return false }
        let waiting = thread == ThreadMessage.globalThread ? supervisorPanel.isAwaitingReply : threadStreams.isAwaiting(thread)
        return waiting || threadStreams.draft(for: thread) != nil
    }

    /// Esc in a thread while the Supervisor answers the user there: stops that turn and does
    /// nothing else (focus and the composer's text stay). The draft goes at once and nothing
    /// more of that reply is shown; the wait ends with the turn. False when there was nothing
    /// to stop, so Esc does what it does otherwise.
    public func stopSupervisorTurn(in thread: String) -> Bool {
        let message = ClientMessage.stopSupervisorTurn(thread: thread)
        guard connection == .connected, isSupervisorAnswering(in: thread), message.isServed(by: hostFeatures) else {
            return false
        }
        onSend(message)
        threadStreams.stop(thread)
        return true
    }

    /// Whether "New conversation" can be asked for in `thread` now: nothing answers there,
    /// and the project (if it is one) is not busy with other work.
    public func canStartNewSupervisorConversation(in thread: String) -> Bool {
        let busy = thread != ThreadMessage.globalThread && projectPage?.projectPath == thread && projectPage?.busy == true
        return connection == .connected && !isSupervisorAnswering(in: thread) && !busy
            && ClientMessage.newSupervisorConversation(thread: thread).isServed(by: hostFeatures)
    }

    /// The hint of the key that stops an answer, from `ShortcutCatalog`.
    public static var stopHint: String {
        AssistantKeys.hint(for: .cancel, in: .thread, or: "Esc")
    }

    /// "New conversation": the host starts the thread afresh and sends it again.
    public func startNewSupervisorConversation(in thread: String) {
        guard canStartNewSupervisorConversation(in: thread) else { return }
        onSend(.newSupervisorConversation(thread: thread))
    }

    // MARK: Host messages

    /// Whether this client shows `thread`: the panel's, or the open project's. A draft of any
    /// other thread is not kept, so at most two exist.
    func showsThread(_ thread: String) -> Bool {
        thread == ThreadMessage.globalThread || thread == projectPage?.projectPath
    }

    func applyThreadDelta(thread: String, messageId: UUID, offset: Int, text: String) {
        guard showsThread(thread) else { return }
        threadStreams.apply(thread: thread, messageId: messageId, offset: offset, text: text)
    }

    func applyThreadActivity(thread: String, messageId: UUID, activity: ThreadActivity) {
        guard showsThread(thread) else { return }
        threadStreams.apply(thread: thread, messageId: messageId, activity: activity)
        // A panel turn that ended with no reply (stopped) ends the panel's wait.
        if activity == .ended, thread == ThreadMessage.globalThread {
            supervisorPanel.noteError()
        }
    }
}
