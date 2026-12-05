import Foundation

/// What one run's tool calls may still take from the host: bytes of tool output, git
/// subprocesses, reads that reach GitHub through the app's own `gh` call, and scans of the
/// Studio's disk (housekeeping's leftovers and folder sizes). The registry
/// spends a call's cost before its handler runs and refuses a call whose cost is spent, so
/// a reply that asks for everything at once still stops at these bounds.
struct RunAllowance: Equatable, Sendable {
    /// Git processes one run may start.
    static let subprocessesPerRun = 24
    /// GitHub-backed reads one run may make.
    static let externalPerRun = 2
    /// Disk scans one run may start (Z3 M11): each can take tens of seconds and reaches every client.
    static let scansPerRun = 4
    static let noBytes = "refused: this run has read all it may"
    static let noSubprocesses = "refused: this run has started all the git commands it may"
    static let noExternal = "refused: this run has asked GitHub all it may"
    static let noScans = "refused: this run has scanned the disk all it may; use what the last scan said"

    /// Tool output the run may still receive.
    var bytes: Int
    /// Git processes the run may still start.
    var subprocesses: Int
    /// GitHub-backed reads the run may still make.
    var external: Int
    /// Disk scans the run may still start.
    var scans: Int

    init(bytes: Int, subprocesses: Int = subprocessesPerRun, external: Int = externalPerRun, scans: Int = scansPerRun) {
        self.bytes = bytes
        self.subprocesses = subprocesses
        self.external = external
        self.scans = scans
    }

    /// The full allowance of a run of this kind.
    init(kind: SupervisorRunKind) {
        self.init(bytes: kind.toolBytes)
    }

    /// Takes one call's cost; nil when it was taken, else why the call is refused.
    mutating func spend(_ cost: SupervisorTool.Cost) -> String? {
        switch cost {
        case .none:
            return nil
        case .subprocess:
            guard subprocesses > 0 else { return Self.noSubprocesses }
            subprocesses -= 1
            return nil
        case .external:
            guard external > 0 else { return Self.noExternal }
            external -= 1
            return nil
        case .scan:
            guard scans > 0 else { return Self.noScans }
            scans -= 1
            return nil
        }
    }
}

extension SupervisorRunKind {
    /// Bytes of tool output one run of this kind may receive. Sized so that a run that read
    /// all of it can still afford one more request under its cap.
    var toolBytes: Int {
        switch self {
        case .summary: 64 << 10
        case .ideas, .chat, .briefing: 128 << 10
        case .doctor: 192 << 10
        }
    }
}
