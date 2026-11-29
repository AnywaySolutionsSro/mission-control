import Foundation
import MCProtocol

public enum PortScanError: Error, Equatable, Sendable {
    case commandFailed(String)
}

/// Finds the ports one session listens on.
public protocol PortScanning: Sendable {
    /// `tmuxName` is the session's name, as `PortWatcher` resolves it; `PortScanner` finds
    /// the session's processes by its id.
    func scan(sessionId: String, tmuxName: String) async throws -> [SessionPort]
}

/// The session's root processes (`HostEngine.rootPIDs(of:)`) → their process trees (`ps`) →
/// those processes' TCP listeners (`lsof`), each run with an argument array and bounded
/// output. The app's own process and everything below it are never scanned, so its sockets
/// are never reported.
public struct PortScanner: PortScanning {
    static let ps = URL(fileURLWithPath: "/bin/ps")
    static let lsof = URL(fileURLWithPath: "/usr/sbin/lsof")
    /// Output cap for each `ps`/`lsof` run.
    public static let outputLimit = 1 << 20
    public static let timeout: Duration = .seconds(5)

    private let runner: any ProcessRunning
    /// A session id's root processes.
    private let rootPIDs: @Sendable (String) async throws -> [Int32]
    private let ownPID: Int32

    public init(
        runner: any ProcessRunning,
        rootPIDs: @escaping @Sendable (String) async throws -> [Int32],
        ownPID: Int32
    ) {
        self.runner = runner
        self.rootPIDs = rootPIDs
        self.ownPID = ownPID
    }

    public func scan(sessionId: String, tmuxName: String) async throws -> [SessionPort] {
        let roots = try await rootPIDs(sessionId)
        guard !roots.isEmpty else { return [] }
        return try await Self.scan(
            roots: [(sessionId, roots)], runner: runner, ownPID: ownPID, maxPIDs: ProcessTree.maxDescendants).ports
    }
}

/// What one scan over several owners found: their ports, and the owners left out because
/// their processes did not fit in the scan's `maxPIDs`.
struct PortScanResult: Equatable, Sendable {
    let ports: [SessionPort]
    let skipped: [String]
}

extension PortScanner {
    /// One scan for several owners (sessions), the one both the port watcher (one owner) and
    /// the supervisor (every readable session) run: one `ps` for the process table, each
    /// owner's tree from its roots (`ProcessTree.descendants`, at most 512 processes, never
    /// `ownPID` or anything below it), then one `lsof` over all of them when there is any.
    /// Owners are taken in order; one whose tree would pass `maxPIDs` in all is skipped and
    /// named in `skipped`, and the next is still tried. A port is the owner's only when the
    /// listening pid is in the owner's own tree (`PortFilter.ports`).
    ///
    /// `lsof -F` escapes control characters in a command name (`\n`, `^J`), which is what
    /// keeps a program from forging a `p` (pid) line; a `c` value that still holds one is not
    /// trusted and reads as unknown.
    static func scan(
        roots: [(id: String, roots: [Int32])], runner: any ProcessRunning, ownPID: Int32, maxPIDs: Int
    ) async throws -> PortScanResult {
        let table = try await output(runner, ps, ["-A", "-o", "pid=,ppid="], emptyStatus: nil)
        let tree = ProcessTree(psOutput: table)
        var trees: [(id: String, pids: [Int32])] = []
        var skipped: [String] = []
        var taken = 0
        for owner in roots {
            let pids = tree.descendants(of: owner.roots, excluding: ownPID)
            guard !pids.isEmpty else { continue }
            guard taken + pids.count <= maxPIDs else {
                skipped.append(owner.id)
                continue
            }
            taken += pids.count
            trees.append((owner.id, pids))
        }
        guard !trees.isEmpty else { return PortScanResult(ports: [], skipped: skipped) }
        let all = Array(Set(trees.flatMap(\.pids))).sorted()
        let listing = try await output(runner, lsof, lsofArguments(pids: all), emptyStatus: 1)
        let listeners = ListenerParser.parse(listing).map(trustedName)
        let ports = trees.flatMap { PortFilter.ports(sessionId: $0.id, listeners: listeners, pids: Set($0.pids)) }
        return PortScanResult(ports: ports, skipped: skipped)
    }

    /// The listener, with its command name dropped (read as unknown) when it holds a control
    /// character `lsof` should have escaped.
    static func trustedName(_ listener: Listener) -> Listener {
        guard listener.command.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return listener }
        return Listener(pid: listener.pid, command: "", name: listener.name)
    }

    /// `-n -P`: no name lookups; `+c 0`: whole command names; `-a`: TCP listeners AND these pids.
    static func lsofArguments(pids: [Int32]) -> [String] {
        ["-n", "-P", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-a", "-p", pids.map(String.init).joined(separator: ","), "-F", "pcn"]
    }

    /// The command's stdout. `emptyStatus` is a status that means "nothing found" (lsof
    /// exits 1 when no file matches); any other non-zero status is an error.
    static func output(
        _ runner: any ProcessRunning, _ executable: URL, _ args: [String], emptyStatus: Int32?
    ) async throws -> String {
        let result = try await runner.run(executable, args, stdin: nil)
        if result.status == 0 { return String(decoding: result.stdout, as: UTF8.self) }
        if result.status == emptyStatus { return "" }
        throw PortScanError.commandFailed(executable.lastPathComponent + " exited with \(result.status)")
    }
}
