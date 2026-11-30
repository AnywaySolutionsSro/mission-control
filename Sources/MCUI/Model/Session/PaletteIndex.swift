import Foundation
import Synchronization

/// A session's palette rows, built and sanitized once per catalog (`CommandPalette.index`),
/// with their names and summaries folded for ranking. A keystroke only ranks: it sanitizes
/// nothing and asks the host nothing (spec §8a.1).
public struct PaletteIndex: Equatable, Sendable {
    public let rows: [PaletteRow]
    private let names: [String]
    private let summaries: [String]
    /// Which build this is: two indexes are equal only when they are the same build.
    let version: UUID

    init(rows: [PaletteRow]) {
        self.rows = rows
        names = rows.map { Self.name(of: $0.title) }
        summaries = rows.map { $0.summary.lowercased() }
        version = UUID()
    }

    /// The marks a title may start with, which ranking leaves out: a command's `/`, an agent's
    /// `@`, a place's `›`.
    static let marks: Set<Character> = ["/", "@", Character(CommandPalette.placeMark)]

    /// A title as ranking compares it: without its leading mark, lower-cased.
    static func name(of title: String) -> String {
        (title.first.map(marks.contains) == true ? String(title.dropFirst()) : title).lowercased()
    }

    public static func == (lhs: PaletteIndex, rhs: PaletteIndex) -> Bool {
        lhs.version == rhs.version
    }

    /// The rows matching `query` best first (`SlashCommands.rank`: exact name, prefix,
    /// contains, summary; ties keep section and catalog order), of those `include` keeps,
    /// at most `limit`. `hidden` counts the matches past the limit.
    public func ranked(query: String, limit: Int, include: (PaletteRow) -> Bool = { _ in true }) -> RankedRows {
        let count = max(limit, 0)
        let query = CommandPalette.normalized(query)
        var matches: [(rank: Int, index: Int)] = []
        for index in rows.indices where include(rows[index]) {
            if query.isEmpty {
                matches.append((0, index))
            } else if let rank = SlashCommands.rank(folded: names[index], summary: summaries[index], query: query) {
                matches.append((rank, index))
            }
        }
        if !query.isEmpty {
            matches.sort { ($0.rank, $0.index) < ($1.rank, $1.index) }
        }
        return RankedRows(rows: matches.prefix(count).map { rows[$0.index] }, hidden: max(matches.count - count, 0))
    }
}

/// What a query shows: the rows, and how many more matched past the limit.
public struct RankedRows: Equatable, Sendable {
    public let rows: [PaletteRow]
    public let hidden: Int

    public static let none = RankedRows(rows: [], hidden: 0)
}

/// Counts the catalog strings sanitized while it is set (`CommandPalette.$probe`): the
/// budget test proves a keystroke sanitizes none.
public final class SanitizeProbe: Sendable {
    private let calls = Mutex(0)

    public init() {}

    public var count: Int { calls.withLock { $0 } }

    func record() {
        calls.withLock { $0 += 1 }
    }
}
