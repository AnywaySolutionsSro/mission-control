import Foundation
import MCProtocol
import Observation

/// One reply the Supervisor is writing, as this client holds it. Its own observable object,
/// so a delta redraws its row and nothing else.
@MainActor
@Observable
public final class ThreadDraftModel: Identifiable {
    /// The id the whole reply will have (`threadMessage`).
    public let id: UUID
    /// The host's text so far (already cleaned there; sanitized again for display).
    public private(set) var text: String
    /// What the Supervisor is doing now, one line, or nil.
    public private(set) var activity: String?
    @ObservationIgnored private(set) var scalars: Int
    /// A delta did not fit: the draft keeps what it has and waits for the whole reply.
    @ObservationIgnored private(set) var isWaiting = false

    init(id: UUID, text: String) {
        self.id = id
        self.text = text
        scalars = text.unicodeScalars.count
    }

    /// Applies a delta: offset 0 starts the text again; the draft's own length appends;
    /// anything else, or text past `ThreadStreamWire.maxDraftBytes`, makes it wait for the
    /// whole reply.
    func apply(offset: Int, text more: String) {
        let base = offset == 0 ? 0 : text.utf8.count
        if base + more.utf8.count > ThreadStreamWire.maxDraftBytes {
            isWaiting = true
        } else if offset == 0 {
            text = more
            scalars = more.unicodeScalars.count
            isWaiting = false
        } else if offset + more.unicodeScalars.count <= scalars {
            // Already applied: a delta sent again changes nothing.
            return
        } else if !isWaiting, offset == scalars {
            text.unicodeScalars.append(contentsOf: more.unicodeScalars)
            scalars += more.unicodeScalars.count
        } else {
            isWaiting = true
        }
    }

    func setActivity(_ line: String?) {
        guard activity != line else { return }
        activity = line
    }
}

/// The replies being written in the threads this client shows (assistant spec §8.6), by
/// thread key: a project's path or `ThreadMessage.globalThread`. At most one per thread.
/// The whole reply (`threadMessage`, same id) or the turn's end replaces it, so a missed
/// delta costs nothing.
@MainActor
@Observable
public final class ThreadStreams {
    /// The draft of each thread. Changes only when a draft starts or ends.
    public private(set) var drafts: [String: ThreadDraftModel] = [:]
    /// The threads where this client sent a message and has no answer or end yet.
    @ObservationIgnored private(set) var awaiting: Set<String> = []
    /// Replies the user stopped (newest last, at most `maxStopped`), and threads stopped
    /// before their reply's first delta: nothing more of them is shown.
    @ObservationIgnored private(set) var stopped: [UUID] = []
    @ObservationIgnored private(set) var stoppedThreads: Set<String> = []
    static let maxStopped = 16

    public init() {}

    public func draft(for thread: String) -> ThreadDraftModel? {
        drafts[thread]
    }

    /// This client sent a message to `thread`: a new turn, which may be stopped.
    func noteSent(_ thread: String) {
        awaiting.insert(thread)
        stoppedThreads.remove(thread)
    }

    func isAwaiting(_ thread: String) -> Bool {
        awaiting.contains(thread)
    }

    /// The thread's turn is over for this client (an error, or the project no longer busy).
    func settle(_ thread: String) {
        awaiting.remove(thread)
        stoppedThreads.remove(thread)
    }

    /// The user stopped `thread`'s turn: its draft goes now, and nothing more of that reply shows.
    func stop(_ thread: String) {
        if let draft = drafts.removeValue(forKey: thread) {
            remember(draft.id)
        } else {
            stoppedThreads.insert(thread)
        }
    }

    /// Whether a reply's deltas and activity are to be dropped; a reply that starts in a
    /// thread stopped before its first delta is remembered as stopped.
    private func isStopped(_ thread: String, _ messageId: UUID) -> Bool {
        if stopped.contains(messageId) { return true }
        guard stoppedThreads.contains(thread) else { return false }
        remember(messageId)
        return true
    }

    private func remember(_ messageId: UUID) {
        stopped = Array((stopped + [messageId]).suffix(Self.maxStopped))
    }

    /// A `threadDelta`. A delta for a reply the client holds no draft of starts one only at
    /// offset 0 and within the bound; later ones wait for the whole reply.
    func apply(thread: String, messageId: UUID, offset: Int, text: String) {
        guard !isStopped(thread, messageId) else { return }
        if let draft = drafts[thread], draft.id == messageId {
            draft.apply(offset: offset, text: text)
        } else if offset == 0, text.utf8.count <= ThreadStreamWire.maxDraftBytes {
            drafts[thread] = ThreadDraftModel(id: messageId, text: text)
        }
    }

    /// A `threadActivity`: a tool's line while it runs, or the end of a turn with no reply.
    func apply(thread: String, messageId: UUID, activity: ThreadActivity) {
        switch activity {
        case .ended:
            settle(thread)
            if drafts[thread]?.id == messageId { drafts[thread] = nil }
        case .tool where isStopped(thread, messageId):
            return
        case .tool(let name, let phase):
            let draft = drafts[thread] ?? ThreadDraftModel(id: messageId, text: "")
            guard draft.id == messageId else { return }
            if drafts[thread] == nil { drafts[thread] = draft }
            draft.setActivity(phase == .running ? Self.line(name) : nil)
        }
    }

    /// A whole message of a thread: a Supervisor reply ends that thread's draft.
    func apply(_ message: ThreadMessage) {
        guard message.role == .supervisor else { return }
        settle(message.projectPath)
        if drafts[message.projectPath] != nil { drafts[message.projectPath] = nil }
    }

    /// The thread was sent whole again, or this client stopped showing it.
    func clear(_ thread: String) {
        guard drafts[thread] != nil else { return }
        drafts[thread] = nil
    }

    /// A tool's line: its name as words ("read_file" reads "Read file…").
    static func line(_ name: String) -> String {
        let words = CardText.plain(name.replacingOccurrences(of: "_", with: " "), maxLength: 48)
        return (words.prefix(1).uppercased() + words.dropFirst()) + "…"
    }
}
