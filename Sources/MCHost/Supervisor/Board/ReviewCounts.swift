import Foundation
import MCProtocol

/// How many files each finished session changed that the user has not reviewed, as last
/// counted, with the session's last activity at that count. Bounded: when full, the entry
/// used least recently is dropped, one at a time.
struct ReviewCounts: Sendable {
    /// One count per step the board can hold.
    static let capacity = BoardLimits.goals * BoardLimits.steps

    private var entries: [String: (at: Date, files: Int, used: UInt64)] = [:]
    private var tick: UInt64 = 0

    var count: Int { entries.count }

    /// The count for the session at that last activity, or nil (none, or counted at another).
    mutating func files(of sessionId: String, at: Date) -> Int? {
        guard let entry = entries[sessionId], entry.at == at else { return nil }
        tick += 1
        entries[sessionId]?.used = tick
        return entry.files
    }

    mutating func set(_ sessionId: String, at: Date, files: Int) {
        if entries[sessionId] == nil, entries.count >= Self.capacity,
           let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
        }
        tick += 1
        entries[sessionId] = (at, files, tick)
    }

    func contains(_ sessionId: String) -> Bool {
        entries[sessionId] != nil
    }
}
