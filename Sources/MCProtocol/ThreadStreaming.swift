import Foundation

/// What the Supervisor is doing in a thread while it answers, beside its streamed text
/// (`ServerMessage.threadActivity`). Never a tool's output: only its name and phase.
public enum ThreadActivity: Codable, Sendable, Hashable {
    /// One of the Supervisor's own tools (`SupervisorTools`), by its registered name.
    case tool(name: String, phase: ToolPhase)
    /// The turn is over without a reply in the thread (stopped, refused or failed): the
    /// client drops the draft of `messageId`. A turn that answered ends with its
    /// `threadMessage` instead.
    case ended

    public enum ToolPhase: String, Codable, Sendable, Hashable {
        case running, finished, refused
    }
}

/// The wire rules of a streamed answer (assistant spec §8.6). The host sends a turn's text as
/// it comes as `threadDelta`s that append to the reply being drafted; the whole message
/// follows as `threadMessage` with the same id, so a missed delta costs nothing.
public enum ThreadStreamWire {
    /// The most text one thread's draft holds, in UTF-8 bytes (the size of a stored reply).
    public static let maxDraftBytes = 16 << 10
    /// The longest tool name an activity carries, in UTF-8 bytes.
    public static let maxToolNameBytes = 64
}

extension ClientMessage {
    /// The key of a thread a client names in `stopSupervisorTurn` and
    /// `newSupervisorConversation`: a listed project's path, or `ThreadMessage.globalThread`.
    public var supervisorThread: String? {
        switch self {
        case .stopSupervisorTurn(let thread), .newSupervisorConversation(let thread): thread
        default: nil
        }
    }
}
