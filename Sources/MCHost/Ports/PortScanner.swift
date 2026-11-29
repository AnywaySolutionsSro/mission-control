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

    /// The runner the app scans with: real `ps` and `lsof`, a 5 s deadline, 1 MiB of output.
    /// Only the composition root (`HostRuntime`) uses it.
    public static func liveRunner() -> any ProcessRunning {
        SystemProcessRunner(timeout: timeout, outputLimit: outputLimit)
    }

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
        let table = try await run(Self.ps, ["-A", "-o", "pid=,ppid="], emptyStatus: nil)
        let pids = ProcessTree(psOutput: table).descendants(of: roots, excluding: ownPID)
        guard !pids.isEmpty else { return [] }
        let listing = try await run(Self.lsof, Self.lsofArguments(pids: pids), emptyStatus: 1)
        return PortFilter.ports(sessionId: sessionId, listeners: ListenerParser.parse(listing), pids: Set(pids))
    }

    /// `-n -P`: no name lookups; `+c 0`: whole command names; `-a`: TCP listeners AND these pids.
    static func lsofArguments(pids: [Int32]) -> [String] {
        ["-n", "-P", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-a", "-p", pids.map(String.init).joined(separator: ","), "-F", "pcn"]
    }

    /// The command's stdout. `emptyStatus` is a status that means "nothing found" (lsof
    /// exits 1 when no file matches); any other non-zero status is an error.
    private func run(_ executable: URL, _ args: [String], emptyStatus: Int32?) async throws -> String {
        let result = try await runner.run(executable, args, stdin: nil)
        if result.status == 0 { return String(decoding: result.stdout, as: UTF8.self) }
        if result.status == emptyStatus { return "" }
        throw PortScanError.commandFailed(executable.lastPathComponent + " exited with \(result.status)")
    }
}
