import Foundation
import MCProtocol

/// Which processes a session's work runs under: what the health sample adds up and what
/// the port scanner looks under. Nothing here reads or types into a pane.
extension HostEngine {
    /// At most this many root processes are taken for one session.
    static let maxRootPIDs = 512
    /// How long a transport may take to say which process it runs (a transport still
    /// attaching to its broker may take longer); after that the session has no roots this time.
    static let identityWait: Duration = .milliseconds(250)

    /// The session's root processes (at most `maxRootPIDs`):
    ///
    /// - a driven session with a live agent: its transport's process;
    /// - a session open in a terminal: the processes of its tmux window's panes;
    /// - otherwise (no agent, an unknown session, a store or tmux that fails, a transport
    ///   that does not answer within `identityWait`): none.
    func rootPIDs(of sessionId: String) async -> [Int32] {
        if let transport = registry.transport(sessionId) {
            return await Self.pid(of: transport)
        }
        guard let session = try? session(sessionId), session.drive == .terminal else { return [] }
        return Array(((try? await tmux.panePIDs(name: session.name)) ?? []).prefix(Self.maxRootPIDs))
    }

    /// `rootPIDs(of:)` for many sessions at once, keyed by session id: the transports are
    /// asked together, each within `identityWait`, and tmux once (`list-panes -a`) for every
    /// session open in a terminal.
    func rootPIDs(of sessions: [SessionInfo]) async -> [String: [Int32]] {
        let transports = sessions.compactMap { session in registry.transport(session.id).map { (session.id, $0) } }
        var roots: [String: [Int32]] = [:]
        await withTaskGroup(of: (String, [Int32]).self) { group in
            for (id, transport) in transports {
                group.addTask { (id, await Self.pid(of: transport)) }
            }
            for await (id, pids) in group {
                roots[id] = pids
            }
        }
        let terminal = sessions.filter { $0.drive == .terminal && roots[$0.id] == nil }
        guard !terminal.isEmpty else { return roots }
        let listing = try? await tmux.execute(["list-panes", "-a", "-F", "#{session_name} #{pane_pid}"])
        let panes = Self.panes(String(decoding: listing?.stdout ?? Data(), as: UTF8.self))
        for session in terminal {
            roots[session.id] = Array((panes[session.name] ?? []).prefix(Self.maxRootPIDs))
        }
        return roots
    }

    /// The transport's process, or none once it is gone or when it does not say within
    /// `identityWait`.
    static func pid(of transport: any AgentTransport) async -> [Int32] {
        let outcome = await BoundedWork.run(within: identityWait) { await transport.identity()?.pid }
        guard case .finished(let pid?) = outcome, pid > 0 else { return [] }
        return [pid]
    }

    /// `tmux list-panes -a -F '#{session_name} #{pane_pid}'`: each tmux session's pane
    /// processes. Lines that are not a name and a positive pid are skipped; the text is read
    /// within `HealthParsers.lines`' bounds.
    static func panes(_ text: String) -> [String: [Int32]] {
        var panes: [String: [Int32]] = [:]
        for line in HealthParsers.lines(text) {
            let fields = line.split(separator: " ")
            guard fields.count == 2, let pid = Int32(fields[1]), pid > 0 else { continue }
            panes[String(fields[0]), default: []].append(pid)
        }
        return panes
    }
}
