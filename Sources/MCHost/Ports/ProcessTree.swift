import Foundation

/// The machine's processes as parent links, read from `ps -A -o pid=,ppid=`.
struct ProcessTree: Equatable, Sendable {
    /// At most this many `ps` lines are read; the rest is ignored.
    static let maxLines = 100_000
    /// A session's tree is cut at this many processes (and so is the `lsof -p` list).
    static let maxDescendants = 512

    private(set) var children: [Int32: [Int32]] = [:]
    private(set) var known: Set<Int32> = []

    /// Each line is `<pid> <ppid>` with any surrounding blanks; other lines are skipped.
    init(psOutput: String) {
        for line in psOutput.split(separator: "\n").prefix(Self.maxLines) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 2, let pid = Int32(fields[0]), let ppid = Int32(fields[1]), pid > 0, ppid >= 0
            else { continue }
            known.insert(pid)
            children[ppid, default: []].append(pid)
        }
    }

    /// `roots` that exist and all their descendants, breadth first, at most `limit` of them,
    /// sorted. `excluded` (the app itself) is never included, and neither is anything below it.
    func descendants(of roots: [Int32], excluding excluded: Int32, limit: Int = maxDescendants) -> [Int32] {
        var queue = roots.filter { known.contains($0) && $0 != excluded }
        var seen = Set(queue)
        var index = 0
        while index < queue.count, seen.count < limit {
            for child in children[queue[index], default: []] where child != excluded && !seen.contains(child) {
                guard seen.count < limit else { break }
                seen.insert(child)
                queue.append(child)
            }
            index += 1
        }
        return Array(queue.prefix(limit)).sorted()
    }
}
