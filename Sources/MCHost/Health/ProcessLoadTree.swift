import Foundation
import MCProtocol

/// The process table as a tree, to add up what each session's processes use.
/// (`ProcessTree`, in Ports, is the parent links alone.)
struct ProcessLoadTree {
    /// A session with more processes than this is counted only this far.
    static let maxProcessesPerSession = 2_048

    private let rows: [Int32: HealthParsers.ProcessRow]
    private let children: [Int32: [Int32]]

    init(_ rows: [HealthParsers.ProcessRow]) {
        var byPid: [Int32: HealthParsers.ProcessRow] = [:]
        var children: [Int32: [Int32]] = [:]
        for row in rows where byPid[row.pid] == nil {
            byPid[row.pid] = row
            // pid 0 and 1 parent everything; a row that is its own parent is not a tree.
            if row.ppid != row.pid {
                children[row.ppid, default: []].append(row.pid)
            }
        }
        self.rows = byPid
        self.children = children
    }

    /// All cores together, 0…100: the summed `%CPU` over the core count.
    func overallCPU(cores: Int) -> Double {
        let total = rows.values.reduce(0) { $0 + $1.cpuPercent }
        return min(total / Double(max(cores, 1)), 100)
    }

    /// How many of `pids` are running, each counted once.
    func running(_ pids: [Int32]) -> Int {
        Set(pids).filter { rows[$0] != nil }.count
    }

    /// The session's root processes and everything under them, each counted once, bounded.
    func load(roots: [Int32], sessionId: String, name: String) -> SessionLoad? {
        var seen: Set<Int32> = []
        var queue = roots.filter { rows[$0] != nil }
        guard !queue.isEmpty else { return nil }
        var cpu = 0.0
        var rss: UInt64 = 0
        while let pid = queue.popLast(), seen.count < Self.maxProcessesPerSession {
            guard seen.insert(pid).inserted, let row = rows[pid] else { continue }
            cpu += row.cpuPercent
            // Each row is at most 2^40 KiB and there are at most 2^11: no overflow.
            rss += row.rssKiB * 1_024
            queue += children[pid] ?? []
        }
        let elapsed = roots.compactMap { rows[$0]?.elapsedSeconds }.max()
        return SessionLoad(
            sessionId: sessionId, name: name, cpuPercent: cpu, rssBytes: rss, processCount: seen.count, elapsedSeconds: elapsed)
    }
}
