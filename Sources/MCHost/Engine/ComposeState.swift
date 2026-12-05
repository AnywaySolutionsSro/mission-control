import Foundation
import MCProtocol

/// What the engine keeps for the composer and the session commands, beside each session's
/// driver (`HostEngine+Compose`, `+Commands`, `+Catalog`). Bounded: every map is capped or
/// forgotten with its session (`forget(sessionId:)`).
struct ComposeState {
    /// Messages whose `clientId` the engine remembers (`RecentInputs`).
    var inputs = RecentInputs()
    /// Repeats without a connection of their own, waiting for the first send's answer.
    var repeatWaiters: [UUID: [RepeatWaiter]] = [:]

    /// One repeat waiting for the first send's answer; `id` lets a cancelled one go alone.
    struct RepeatWaiter {
        let id: UUID
        let continuation: CheckedContinuation<[ServerMessage], Never>
    }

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
    /// What each session's live agent was asked about the servers turned off in Octopod
    /// (`HostEngine+McpOff`).
    var mcpOff: [String: McpOffAsked] = [:]

    /// A removed session's state. Its tracked messages age out with the others.
    mutating func forget(sessionId: String) {
        catalogs[sessionId] = nil
        mcp[sessionId] = nil
        extraDirectories[sessionId] = nil
        forkedFrom[sessionId] = nil
        mcpOff[sessionId] = nil
    }
}
