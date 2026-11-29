import Darwin
import Foundation
import MCProtocol
import MCSocket

extension HostEngine {
    /// The port watcher for this engine's sessions: their processes (`rootPIDs(of:)`), `ps`
    /// and `lsof` through `runner` (by default with a 5 s deadline and 1 MiB of output),
    /// never this process's own sockets. Sign-in links come from each session's recent output.
    public nonisolated func makePortWatcher(
        runner: any ProcessRunning = SystemProcessRunner(timeout: PortScanner.timeout, outputLimit: PortScanner.outputLimit)
    ) -> PortWatcher {
        // The engine does not hold its watcher, so these are no cycle.
        let scanner = PortScanner(runner: runner, rootPIDs: { await self.rootPIDs(of: $0) }, ownPID: getpid())
        return PortWatcher(
            scanner: scanner,
            resolve: { [weak self] id in await self?.sessionName(of: id) },
            sessions: { await self.sessionIds() },
            signIns: { id, _, ports in await self.signInLinks(sessionId: id, ports: ports) },
            log: log
        )
    }

    /// Every known session's id (none when the store fails).
    func sessionIds() -> [String] {
        ((try? store.sessions()) ?? []).map(\.id)
    }

    /// The name of a known session, or nil (unknown, or the store failed).
    func sessionName(of sessionId: String) -> String? {
        (try? session(sessionId))?.name
    }
}

extension PortWatcher {
    /// Handles `watchPorts`, `unwatchPorts` and `authorizeForward` from one control connection, pushing `ports`
    /// replies to it. False for any other message.
    func intercept(_ message: ClientMessage, client: UUID, writer: ClientWriter) async -> Bool {
        switch message {
        case .watchPorts(let sessionId):
            // Never waits: the watcher serves every connection, and one slow client must not hold it.
            await watch(sessionId, client: client) { await writer.push($0, lane: .push) }
        case .unwatchPorts(let sessionId):
            unwatch(sessionId, client: client)
        case .authorizeForward(let port):
            let address = await authorize(port: port, client: client)
            await writer.push(.forwardAuthorized(port: port, address: address), lane: .interactive)
        default:
            return false
        }
        return true
    }
}
