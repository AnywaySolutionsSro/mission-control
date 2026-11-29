import Foundation
import MCProtocol

/// Which processes a session's work runs under: what the health sample adds up and what
/// the port scanner looks under. Nothing here reads or types into a pane.
extension HostEngine {
    /// At most this many root processes are taken for one session.
    static let maxRootPIDs = 512

    /// The session's root processes (at most `maxRootPIDs`):
    ///
    /// - a driven session with a live agent: its transport's process;
    /// - a session open in a terminal: the processes of its tmux window's panes;
    /// - otherwise (no agent, an unknown session, a store or tmux that fails): none.
    func rootPIDs(of sessionId: String) async -> [Int32] {
        if let transport = registry.transport(sessionId) {
            // None once its process is gone.
            return [await transport.identity()?.pid].compactMap { $0 }.filter { $0 > 0 }
        }
        guard let session = try? session(sessionId), session.drive == .terminal else { return [] }
        return Array(((try? await tmux.panePIDs(name: session.name)) ?? []).prefix(Self.maxRootPIDs))
    }
}
