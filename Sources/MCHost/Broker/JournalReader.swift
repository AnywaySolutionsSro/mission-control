import Foundation

/// One line of a journal file: a record, the mark of a line that was too long to keep
/// (`{seq, at, dropped: <bytes>}`), or the agent's exit (always the last entry).
enum JournalEntry: Codable, Equatable, Sendable {
    case record(JournalRecord)
    case dropped(JournalDrop, at: Date)
    case exit(AgentExit, seq: Int64, at: Date)

    enum CodingKeys: String, CodingKey {
        case seq, at, exit, dropped
    }

    var seq: Int64 {
        switch self {
        case .record(let record): record.seq
        case .dropped(let drop, _): drop.seq
        case .exit(_, let seq, _): seq
        }
    }

    /// The length of the agent's line it carries.
    var lineBytes: Int {
        switch self {
        case .record(let record): record.line.count
        case .dropped, .exit: 0
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.dropped) {
            let bytes = try container.decode(Int.self, forKey: .dropped)
            guard bytes >= 0 else {
                throw DecodingError.dataCorruptedError(forKey: .dropped, in: container, debugDescription: "negative length")
            }
            let milliseconds = try container.decode(Int64.self, forKey: .at)
            self = .dropped(
                JournalDrop(seq: try container.decode(Int64.self, forKey: .seq), bytes: bytes),
                at: Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
            return
        }
        guard container.contains(.exit) else {
            self = .record(try JournalRecord(from: decoder))
            return
        }
        let milliseconds = try container.decode(Int64.self, forKey: .at)
        self = .exit(
            try container.decode(AgentExit.self, forKey: .exit),
            seq: try container.decode(Int64.self, forKey: .seq),
            at: Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
        )
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .record(let record):
            try record.encode(to: encoder)
        case .dropped(let drop, let at):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(drop.seq, forKey: .seq)
            try container.encode(JournalRecord.milliseconds(at), forKey: .at)
            try container.encode(drop.bytes, forKey: .dropped)
        case .exit(let exit, let seq, let at):
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(seq, forKey: .seq)
            try container.encode(JournalRecord.milliseconds(at), forKey: .at)
            try container.encode(exit, forKey: .exit)
        }
    }
}

/// How the agent ended, and the exit's place in the journal.
struct JournalExit: Equatable, Sendable {
    let exit: AgentExit
    let seq: Int64
}

/// What one journal file holds, as far as it can be trusted.
struct JournalFileScan: Equatable, Sendable {
    var records: [JournalRecord] = []
    var drops: [JournalDrop] = []
    var exit: JournalExit?
    var runs: [ClosedRange<Int64>] = []
    /// The bytes of the complete entries.
    var bytes = 0
    /// A complete line was not an entry of this file. Nothing after it was read.
    var corrupt = false
    /// The sequence number after the last good entry.
    var next: Int64

    /// Reads the complete lines of `data`. A last line without its newline is a write that
    /// never finished: it is ignored, and so was never delivered to anyone. A complete line
    /// is corrupt when it does not decode, when its number is not above the one before it
    /// (or is below `floor`), or when its agent line is over the limit.
    static func parse(_ data: Data, floor: Int64, limits: JournalLimits) -> JournalFileScan {
        var scan = JournalFileScan(next: floor)
        let lineCap = BrokerLine.maxBytes(lineBytes: limits.maxLineBytes)
        var start = data.startIndex
        while scan.exit == nil, let newline = data[start...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = data[start..<newline]
            guard let entry = try? BrokerLine.decode(JournalEntry.self, from: line, maxBytes: lineCap),
                  entry.seq >= scan.next, entry.seq <= JournalFileName.maxSeq, entry.lineBytes <= limits.maxLineBytes
            else {
                scan.corrupt = true
                break
            }
            scan.add(entry, bytes: line.count + 1)
            start = data.index(after: newline)
        }
        return scan
    }

    private mutating func add(_ entry: JournalEntry, bytes count: Int) {
        switch entry {
        case .record(let record): records.append(record)
        case .dropped(let drop, _): drops.append(drop)
        case .exit(let exit, let seq, _): self.exit = JournalExit(exit: exit, seq: seq)
        }
        SeqRanges.append(entry.seq, to: &runs)
        bytes += count
        next = entry.seq + 1
    }
}

/// What a set of journal files holds together.
struct JournalScan: Sendable {
    /// Every record that can be trusted, oldest first, each once.
    var records: [JournalRecord] = []
    /// Every mark of a line that was too long to keep, oldest first, each once.
    var drops: [JournalDrop] = []
    var exit: JournalExit?
    /// The lowest sequence number at which a segment stopped making sense. Records from
    /// there on are not in `records`: a replay ends where the journal can no longer vouch
    /// for what came next.
    var corruptAt: Int64?
    /// The highest sequence number the files show was given out.
    var maxSeq: Int64 = 0
    /// The files that hold at least one entry.
    var segments: [JournalSegment] = []
    /// The files that hold no entry and no corrupt line: nothing, or half a line.
    var empties: [JournalFileName] = []

    /// The most bytes a scan reads: twice what the limits let a journal hold (a pinned copy
    /// repeats records; host writes have a reserve of one segment), and room for the two
    /// entries that may overshoot.
    static func budget(_ limits: JournalLimits) -> Int {
        2 * (limits.essentialBytes + limits.segmentBytes + limits.ephemeralBytes) + 2 * BrokerLine.maxBytes(lineBytes: limits.maxLineBytes)
    }

    /// Reads `names` in `directory`, oldest first, up to `budget` bytes. A file that cannot
    /// be read, or that does not fit the budget, throws (`.io`, `.damaged`) unless
    /// `tolerant`: then an unreadable file counts as corrupt from its first record, and
    /// reading stops at the budget. A corrupt pinned copy only loses its own records, which
    /// the segments repeat until a checkpoint drops them.
    static func read(
        directory: URL, names: [JournalFileName], files: any JournalFiles, limits: JournalLimits, budget: Int, tolerant: Bool
    ) throws(JournalFailure) -> JournalScan {
        var scan = JournalScan()
        var remaining = max(budget, 0)
        for name in names.sorted(by: { ($0.seq, $0.stream.rawValue) < ($1.seq, $1.stream.rawValue) }) {
            scan.maxSeq = max(scan.maxSeq, name.issued)
            let read: Data
            do {
                // One byte more than is left, to tell a file that fits from one that does not.
                read = try files.read(directory.appendingPathComponent(name.name, isDirectory: false), limit: remaining + 1)
            } catch {
                guard tolerant else { throw error }
                scan.noteCorrupt(name, at: name.floor)
                continue
            }
            if read.count > remaining, !tolerant { throw .damaged(seq: name.floor) }
            let data = read.prefix(remaining)
            remaining -= data.count
            scan.add(JournalFileScan.parse(data, floor: name.floor, limits: limits), from: name)
        }
        scan.finish()
        return scan
    }

    private mutating func add(_ file: JournalFileScan, from name: JournalFileName) {
        records += file.records
        drops += file.drops
        if name.stream != .pinned, let found = file.exit { exit = found }
        if !file.runs.isEmpty {
            segments.append(JournalSegment(file: name, runs: file.runs, bytes: file.bytes))
            maxSeq = max(maxSeq, file.next - 1)
        } else if !file.corrupt {
            empties.append(name)
        }
        if file.corrupt { noteCorrupt(name, at: file.next) }
    }

    private mutating func noteCorrupt(_ name: JournalFileName, at seq: Int64) {
        guard name.stream != .pinned else { return }
        corruptAt = min(corruptAt ?? seq, seq)
        maxSeq = max(maxSeq, seq)
    }

    private mutating func finish() {
        let cut = corruptAt ?? .max
        records = Self.once(records, before: cut, seq: \.seq)
        drops = Self.once(drops, before: cut, seq: \.seq)
    }

    /// `entries` in order of their numbers, each number once (a pinned copy repeats its
    /// segments' entries), and none at or after `cut`.
    private static func once<Entry>(_ entries: [Entry], before cut: Int64, seq: KeyPath<Entry, Int64>) -> [Entry] {
        var last: Int64 = 0
        var kept: [Entry] = []
        for entry in entries.sorted(by: { $0[keyPath: seq] < $1[keyPath: seq] }) where entry[keyPath: seq] > last && entry[keyPath: seq] < cut {
            kept.append(entry)
            last = entry[keyPath: seq]
        }
        return kept
    }

    /// The records and drops at or before `seq`, as journal entries in order: what a pinned copy holds.
    func entries(through seq: Int64, at date: Date) -> [JournalEntry] {
        let kept = records.filter { $0.seq <= seq }.map(JournalEntry.record) + drops.filter { $0.seq <= seq }.map { .dropped($0, at: date) }
        return kept.sorted { $0.seq < $1.seq }
    }

    /// The records and drops after `after`, and the numbers in `after + 1 ... through` that
    /// are gone. A drop and the exit have numbers of their own, which are not missing records.
    func replay(after: Int64, through: Int64) -> (records: [JournalRecord], gaps: [ClosedRange<Int64>], drops: [JournalDrop]) {
        let rest = records.filter { $0.seq > after }
        let dropped = drops.filter { $0.seq > after }
        let present = (rest.map(\.seq) + dropped.map(\.seq) + [exit?.seq].compactMap { $0 }).sorted()
        return (rest, SeqRanges.gaps(present: present, from: after + 1, through: through), dropped)
    }
}

/// Reads the journal a dead broker left behind.
public enum JournalReader {
    /// Everything in `directory` that can still be trusted. It never throws: a torn last
    /// line is ignored, and from a corrupt record or an unreadable segment on the replay
    /// ends in a gap. Nil when `directory` is not a private folder of this user (a link is
    /// not followed) or holds no journal.
    public static func read(directory: URL, limits: JournalLimits) -> TransportReplay? {
        let files = SystemJournalFiles()
        guard SystemJournalFiles.isPrivateDirectory(directory.path), let listed = try? files.list(directory) else { return nil }
        let names = listed.compactMap(JournalFileName.init)
        guard !names.isEmpty,
              let scan = try? JournalScan.read(
                  directory: directory, names: names, files: files, limits: limits, budget: JournalScan.budget(limits), tolerant: true
              )
        else { return nil }
        let replay = scan.replay(after: 0, through: scan.maxSeq)
        return TransportReplay(records: replay.records, gaps: replay.gaps, drops: replay.drops, exit: scan.exit?.exit)
    }
}
