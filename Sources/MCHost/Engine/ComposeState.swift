import Foundation
import MCProtocol

/// What the engine keeps for the composer and the session commands, beside each session's
/// driver (`HostEngine+Compose`, `+Commands`, `+Catalog`). Bounded: every map is capped or
/// forgotten with its session (`forget(sessionId:)`).
struct ComposeState {
    /// Messages whose `clientId` the engine remembers, to acknowledge a repeat without sending
    /// it again and to route the agent's word about it to the client that sent it.
    static let maxTracked = 4_096

    /// One message a client sent.
    struct Sent {
        let sessionId: String
        /// The connection that sent it: what the agent later says about it goes there. Held
        /// weakly, so a connection that went is released.
        weak var client: ClientOutbox?
        /// Its send is under way.
        var sending = true
        /// What became of it, as far as the engine knows; nil while its send is under way.
        var state: InputState?
    }

    private(set) var sent: [UUID: Sent] = [:]
    /// The order messages were tracked in, oldest first, from `head` on.
    private var order: [UUID] = []
    private var head = 0

    /// Each session's catalog as last announced (`HostEngine+Catalog`).
    var catalogs: [String: SessionCatalog] = [:]
    /// Each session's MCP servers as its agent last reported them.
    var mcp: [String: [McpServerInfo]] = [:]
    /// When each client last searched files, newest last (`HostEngine+Commands`).
    var searches: [UUID: [Date]] = [:]
    /// Folders a session was given with "Add a folder" (Claude's `--add-dir`), in order.
    /// Kept for the host's run: a later launch of the session passes them again.
    var extraDirectories: [String: [String]] = [:]
    /// Codex fork (`thread/fork`) runs only when set: off until a forked thread can be
    /// unloaded from the process that made it (Z1).
    var codexForkEnabled = false
    /// Sessions whose mode switch is under way (`HostEngine+Modes`): one at a time.
    var modeSwitches: Set<String> = []
    /// Sessions made by a fork, with the session they were forked from.
    var forkedFrom: [String: String] = [:]

    /// Remembers a new message. The oldest ones are forgotten past `maxTracked`, half at a
    /// time, so tracking stays linear however many messages are sent.
    mutating func track(_ clientId: UUID, sessionId: String, client: ClientOutbox?) {
        guard sent[clientId] == nil else { return }
        sent[clientId] = Sent(sessionId: sessionId, client: client, sending: true, state: nil)
        order.append(clientId)
        guard order.count - head > Self.maxTracked else { return }
        let cut = head + Self.maxTracked / 2
        for id in order[head..<cut] { sent[id] = nil }
        head = cut
        if head > Self.maxTracked {
            order.removeFirst(head)
            head = 0
        }
    }

    /// Records what became of a tracked message. A message that was dropped or delivered
    /// stays so: a later word about it cannot take that back.
    mutating func note(_ clientId: UUID, _ state: InputState) {
        guard var entry = sent[clientId] else { return }
        if entry.state == .dropped || (entry.state == .delivered && state == .queued) { return }
        entry.state = state
        sent[clientId] = entry
    }

    /// The send of message `clientId` ended (taken, refused, or timed out).
    mutating func sent(_ clientId: UUID) {
        sent[clientId]?.sending = false
    }

    /// What became of message `clientId`, or `fallback` when the engine has no word on it.
    func state(of clientId: UUID, or fallback: InputState) -> InputState {
        sent[clientId]?.state ?? fallback
    }

    /// The answer to taking back message `clientId` that the agent did not take back:
    /// `dropped` when it was dropped meanwhile, else `delivered` (the agent has it).
    func settled(_ clientId: UUID) -> InputState {
        sent[clientId]?.state == .dropped ? .dropped : .delivered
    }

    /// A removed session's state. Its tracked messages age out with the others.
    mutating func forget(sessionId: String) {
        catalogs[sessionId] = nil
        mcp[sessionId] = nil
        extraDirectories[sessionId] = nil
        forkedFrom[sessionId] = nil
    }
}
