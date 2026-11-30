import Foundation
import MCProtocol

/// The Supervisor's answers as they are written (assistant spec §8.6), Stop and New
/// conversation, for the panel's thread (`ThreadMessage.globalThread`) and the open project's.
/// Only with a host that announces `HostFeature.supervisorStreaming`: an older host sends the
/// whole reply at the end and is never sent Stop or New conversation.
extension AppModel {
    /// Whether the Supervisor is answering in `thread` now: a message the panel waits on, or
    /// the open project's run.
    public func isSupervisorAnswering(in thread: String) -> Bool {
        if thread == ThreadMessage.globalThread { return supervisorPanel.isAwaitingReply }
        return projectPage?.projectPath == thread && projectPage?.busy == true
    }

    /// Esc in a thread while the Supervisor answers there: stops that turn and does nothing
    /// else (focus and the draft stay). False when there was nothing to stop, so Esc does
    /// what it does otherwise.
    public func stopSupervisorTurn(in thread: String) -> Bool {
        let message = ClientMessage.stopSupervisorTurn(thread: thread)
        guard connection == .connected, isSupervisorAnswering(in: thread), message.isServed(by: hostFeatures) else {
            return false
        }
        onSend(message)
        return true
    }

    /// Whether "New conversation" can be asked for in `thread` now.
    public func canStartNewSupervisorConversation(in thread: String) -> Bool {
        connection == .connected && !isSupervisorAnswering(in: thread)
            && ClientMessage.newSupervisorConversation(thread: thread).isServed(by: hostFeatures)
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
