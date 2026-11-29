import Darwin
import Foundation
import MCProtocol
import MCSocket

extension HostEngine {
    /// The port watcher for this engine's sessions: their processes (`rootPIDs(of:)`), `ps`
    /// and `lsof` through `runner` (the composition root, `OctopodApp`, passes a `SystemProcessRunner` with `PortScanner.timeout` and `outputLimit`), never this
    /// process's own sockets. Sign-in links come from each session's recent output.
    public nonisolated func makePortWatcher(runner: any ProcessRunning) -> PortWatcher {
        // The engine does not hold its watcher, so these are no cycle.
        let scanner = PortScanner(runner: runner, rootPIDs: { await self.scanRoots(of: $0) }, ownPID: getpid())
        return PortWatcher(
            scanner: scanner,
            resolve: { [weak self] id in await self?.sessionName(of: id) },
            sessions: { await self.sessionIds() },
            signIns: { id, _, ports in await self.signInLinks(sessionId: id, ports: ports) },
            logins: { await self.loginCallbacks() },
            log: log
        )
    }

    /// Who the Codex sign-in's processes are to the scanner. Not a session id: those have
    /// no spaces.
    static let codexLoginOwner = "codex sign-in"

    /// A session's processes, or, for `codexLoginOwner`, the Codex sign-in's.
    func scanRoots(of owner: String) async -> [Int32] {
        guard owner == Self.codexLoginOwner else { return await rootPIDs(of: owner) }
        guard let transport = await lifecycle?.login.codexTransport() else { return [] }
        return await Self.pid(of: transport)
    }

    /// The Codex sign-in under way, with the callback port of the page it gave this host.
    func loginCallbacks() async -> [LoginCallback] {
        guard let port = await lifecycle?.login.codexCallback() else { return [] }
        return [LoginCallback(owner: Self.codexLoginOwner, port: port)]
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
