import Foundation
import MCProtocol
@testable import MCHost

/// What engine tests read or plant that the engine itself never needs. Kept in the test
/// target: none of it is in the app.
extension HostEngine {
    var liveSessionIds: Set<String> { registry.liveIds }

    var backgroundTaskCount: Int { backgroundTasks.count }

    func flaggedSession(_ id: String) -> SessionInfo? {
        (try? session(id)).map(flagged)
    }

    /// Holds `request` as the pending decision `decision`, as the approval wiring will.
    func hold(_ request: ApprovalRequest, as decision: UUID, for sessionId: String) -> PendingApprovals.Added {
        pending.add(request, decision: decision, sessionId: sessionId)
    }

    /// Registers `driver` as the live agent of `sessionId` behind the engine's back, as only
    /// a bug could: for the launch that must then refuse to register a second one.
    func plant(
        _ driver: any AgentSession, transport: (any AgentTransport)? = nil, conversation: String? = nil, for sessionId: String
    ) throws {
        try registry.insert(
            driver, pump: Task {}, transport: transport, generation: -1, conversation: conversation, for: sessionId)
    }

    /// The mode the session's live agent reported at its handshake.
    func agentMode(of sessionId: String) -> PermissionMode? {
        drive.agentModes[sessionId]
    }

    /// How many requests a restore's replay showed that wait for it to settle.
    func replayedCount(_ sessionId: String) -> Int {
        drive.replayed[sessionId]?.count ?? 0
    }

    /// The session's journal is being collected, as `collect` marks it at its start.
    func markCollecting(_ sessionId: String) {
        drive.collecting.insert(sessionId)
    }

    /// Whether the session's journal is being collected.
    func isCollecting(_ sessionId: String) -> Bool {
        drive.collecting.contains(sessionId)
    }

    /// The driver generation whose end finishes the session's collection, as its spawn sets it.
    func useCollector(_ sessionId: String, generation: Int) {
        drive.collectors[sessionId] = generation
    }

    /// Whether only a broker speaks for the session: housekeeping keeps its folder.
    func isBrokerOnly(_ sessionId: String) -> Bool {
        drive.brokerOnly.contains(sessionId)
    }

    /// A session request whose body fails as an agent does.
    func failing(_ sessionId: String, with failure: AgentFailure) async -> [ServerMessage] {
        await withSession(sessionId) { _ in throw failure }
    }
}
