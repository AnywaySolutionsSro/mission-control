import Foundation

/// Why the registry refused.
enum RegistryError: Error, Equatable, Sendable {
    /// The session already has a live agent.
    case alreadyRunning
    /// Another live session holds the conversation.
    case conversationInUse
}

/// The live agents, by session: at most one driver per session, and at most one live
/// session per agent conversation. Owned by `HostEngine`; a value type, so every change is
/// the engine's own.
///
/// It is the owner the engine asks before it starts anything for a session: a second
/// driver on a session, or a second session on a conversation, would have two processes
/// writing one conversation.
struct SessionRegistry {
    private struct Entry {
        let session: any AgentSession
        /// Feeds the driver's events to the engine; it ends after `exited`.
        let pump: Task<Void, Never>
        /// The driver's transport, when the engine saw it made (`DurableTransport`'s failure).
        let transport: (any AgentTransport)?
        /// The conversation the agent reported, lowercased.
        var conversation: String?
    }

    private var entries: [String: Entry] = [:]

    var liveIds: Set<String> { Set(entries.keys) }
    var count: Int { entries.count }

    /// Registers the live agent of `sessionId`. A session that has one keeps it.
    mutating func insert(
        _ session: any AgentSession, pump: Task<Void, Never>, transport: (any AgentTransport)? = nil,
        for sessionId: String
    ) throws(RegistryError) {
        guard entries[sessionId] == nil else { throw .alreadyRunning }
        entries[sessionId] = Entry(session: session, pump: pump, transport: transport, conversation: nil)
    }

    func session(_ id: String) -> (any AgentSession)? {
        entries[id]?.session
    }

    func transport(_ id: String) -> (any AgentTransport)? {
        entries[id]?.transport
    }

    /// The task that feeds the live agent's events to the engine: it ends once the last one
    /// was handled.
    func pump(_ id: String) -> Task<Void, Never>? {
        entries[id]?.pump
    }

    /// The agent is gone, or about to be stopped: its conversation is free again.
    @discardableResult
    mutating func remove(_ id: String) -> (any AgentSession, Task<Void, Never>)? {
        entries.removeValue(forKey: id).map { ($0.session, $0.pump) }
    }

    // MARK: Conversations

    /// The live session bound to `conversation`, compared without case (both agents write UUIDs).
    func holder(of conversation: String) -> String? {
        let wanted = conversation.lowercased()
        return entries.first { $0.value.conversation == wanted }?.key
    }

    func conversation(of sessionId: String) -> String? {
        entries[sessionId]?.conversation
    }

    /// Binds the live session to the conversation its agent reported. Refused while another
    /// live session holds it; a session that is not live binds nothing.
    mutating func bind(conversation: String, to sessionId: String) throws(RegistryError) {
        if let holder = holder(of: conversation), holder != sessionId { throw .conversationInUse }
        entries[sessionId]?.conversation = conversation.lowercased()
    }
}
