import Foundation

/// How much one session's journal may hold.
public struct JournalLimits: Sendable, Equatable {
    /// A segment file is closed once it holds this much.
    public var segmentBytes = 4 << 20
    /// The cap on records a restore needs. At the cap an append is refused, never made room
    /// for. A write to the agent may pass it by one `segmentBytes`: see `Journal.append`.
    public var essentialBytes = 64 << 20
    /// The ring for records the next complete message repeats. Its oldest are dropped first.
    public var ephemeralBytes = 8 << 20
    /// The longest agent line.
    public var maxLineBytes = 8 << 20

    public init(segmentBytes: Int = 4 << 20, essentialBytes: Int = 64 << 20, ephemeralBytes: Int = 8 << 20, maxLineBytes: Int = 8 << 20) {
        self.segmentBytes = segmentBytes
        self.essentialBytes = essentialBytes
        self.ephemeralBytes = ephemeralBytes
        self.maxLineBytes = maxLineBytes
    }
}

public enum JournalFailure: Error, Equatable, Sendable {
    /// The essential cap is reached, or the sequence numbers are used up. Nothing was
    /// dropped to make room.
    case full
    case io(errno: Int32)
    /// The folder is not a private directory of this user.
    case insecureDirectory
    /// The line is longer than `maxLineBytes`.
    case lineTooLarge(bytes: Int)
    /// The agent's exit is journaled: nothing comes after it.
    case finished
    /// The files cannot be trusted from this sequence number on: a record there is corrupt,
    /// or there is more on disk than a journal may hold.
    case damaged(seq: Int64)
    /// A write with this id is already journaled, at this sequence number.
    case duplicateWrite(seq: Int64)
}

/// One session's journal: every line from and to the agent, numbered, in a private folder.
///
/// Owned by one `AgentBroker`. The broker appends a line **before** it delivers it, so
/// whatever a host or the agent has seen is on disk. A failed append changes nothing: the
/// number is given to the next record, and the half-written line is never read.
///
/// Files, all JSON Lines of `{seq, dir, at, id?, line}` (see `JournalEntry`):
/// - `journal-<first seq>.jsonl`: essential records, in segments of `segmentBytes`;
/// - `stream-<first seq>.jsonl`: ephemeral records (an agent line with one of the given
///   prefixes), a ring of `ephemeralBytes` whose oldest segment is dropped first;
/// - `pinned-<N>.jsonl`: a copy of records 1 to N, the handshake, which no checkpoint drops.
///
/// Sizes are the bytes on disk, where an agent line is Base64: about 4/3 of the line.
///
/// A journal cannot be copied: two copies would give the same number to different records.
public struct Journal: ~Copyable, Sendable {
    /// The version of the files' format, for `BrokerMeta.journalVersion`.
    public static let formatVersion = 1
    /// How many write ids are remembered; the oldest are forgotten first.
    static let maxWriteIds = 16_384

    private let directory: URL
    private let limits: JournalLimits
    private let ephemeralPrefixes: [Data]
    private let files: any JournalFiles
    private let clock: @Sendable () -> Date

    /// The segments, oldest first. One without records is a mark (see `placeMark`) or a file
    /// whose only write failed; a checkpoint removes those that nothing needs.
    private var segments: [JournalSegment]
    /// The segment of each stream that still takes records.
    private var active: [JournalStream: JournalFileName] = [:]
    /// The copies of the handshake; one, unless an older one could not be removed.
    private var pinned: [JournalSegment]
    /// Records up to here must survive every checkpoint.
    private var pinThrough: Int64
    /// Records up to here are in a complete pinned copy.
    private var pinCopied: Int64
    private var writeIds: [UUID: Int64] = [:]
    private var writeOrder: [UUID] = []

    /// The number of the last entry; 0 before the first.
    public private(set) var lastSeq: Int64
    /// How the agent ended, once `finish` has journaled it.
    public private(set) var exit: AgentExit?

    /// Opens the journal in `directory`, making the folder (0700) when it is missing, and
    /// goes on after the last number an earlier owner gave out. Throws `.insecureDirectory`
    /// for a folder that others can enter, and `.damaged` for a journal with a corrupt record:
    /// numbers after it may have been delivered, so none may be given out again.
    public init(
        directory: URL, limits: JournalLimits, ephemeralPrefixes: [Data], files: any JournalFiles, clock: @escaping @Sendable () -> Date
    ) throws(JournalFailure) {
        try files.prepare(directory)
        let names = try files.list(directory).compactMap(JournalFileName.init)
        let scan = try JournalScan.read(
            directory: directory, names: names, files: files, limits: limits, budget: JournalScan.budget(limits), tolerant: false
        )
        if let seq = scan.corruptAt { throw .damaged(seq: seq) }
        self.directory = directory
        self.limits = limits
        self.ephemeralPrefixes = ephemeralPrefixes.filter { !$0.isEmpty }
        self.files = files
        self.clock = clock
        segments = scan.segments.filter { $0.file.stream != .pinned }
        pinned = scan.segments.filter { $0.file.stream == .pinned }
        pinThrough = pinned.map(\.file.seq).max() ?? 0
        // A copy that a crash cut short holds fewer records than the journal has up to its
        // number. It is written again before anything it should hold is dropped.
        let through = pinThrough
        let available = scan.records.count { $0.seq <= through } + scan.drops.count { $0.seq <= through }
        let complete = pinned.contains { $0.file.seq == through && SeqRanges.count($0.runs) == available }
        pinCopied = complete ? through : 0
        lastSeq = scan.maxSeq
        exit = scan.exit?.exit
        for record in scan.records { remember(record.id, at: record.seq) }
        // Left over from an earlier owner: files with nothing in them that no longer say
        // where the numbers stand, and pinned copies a newer one replaced.
        for name in scan.empties where name.stream == .pinned || name.seq <= lastSeq { try? files.remove(url(name)) }
        removeStalePinned()
    }

    /// The oldest record still kept; `lastSeq + 1` when none is.
    public var firstSeq: Int64 {
        (segments + pinned).compactMap(\.runs.first?.lowerBound).min() ?? lastSeq + 1
    }

    /// The bytes on disk of essential records, the pinned copy included.
    public var essentialBytes: Int {
        (segments.filter { $0.file.stream == .essential } + pinned).reduce(0) { $0 + $1.bytes }
    }

    /// The bytes on disk of ephemeral records.
    public var ephemeralBytes: Int {
        segments.filter { $0.file.stream == .ephemeral }.reduce(0) { $0 + $1.bytes }
    }

    /// The seq a write with this id was journaled at. The newest `maxWriteIds` are known.
    public func contains(writeId: UUID) -> Int64? {
        writeIds[writeId]
    }

    /// Journals one line and returns its record. A throw leaves `lastSeq` and every earlier
    /// record as they were:
    /// - `.full` at the essential cap. A write to the agent (`.hostToAgent`) may pass the cap
    ///   by up to one `segmentBytes`, so an interrupt or an approval answer still gets through
    ///   when the agent's output has filled the journal;
    /// - `.duplicateWrite` for a write id that is already journaled: nothing is written twice;
    /// - `.io` when the disk refuses, `.lineTooLarge` over `maxLineBytes`, `.finished` after `finish`.
    public mutating func append(_ direction: JournalRecord.Direction, line: Data, id: UUID?) throws(JournalFailure) -> JournalRecord {
        guard exit == nil else { throw .finished }
        // The last number is left for the exit.
        guard lastSeq + 1 < JournalFileName.maxSeq else { throw .full }
        if let id, let seq = writeIds[id] { throw .duplicateWrite(seq: seq) }
        let record = JournalRecord(seq: lastSeq + 1, direction: direction, at: clock(), id: id, line: line)
        let stream = stream(of: record)
        let data = try encoded(.record(record))
        if stream == .essential, essentialBytes + data.count > limits.essentialBytes + reserve(for: direction) { throw .full }
        try write(data, seq: record.seq, to: stream)
        lastSeq = record.seq
        remember(id, at: record.seq)
        if stream == .ephemeral { trimEphemeral() }
        return record
    }

    /// Journals that a line of the agent was too long to keep: the line gets a number, so a
    /// reader sees that something was there. Throws as `append` does for an agent line.
    public mutating func appendDrop(bytes: Int) throws(JournalFailure) -> JournalDrop {
        guard exit == nil else { throw .finished }
        guard lastSeq + 1 < JournalFileName.maxSeq else { throw .full }
        let drop = JournalDrop(seq: lastSeq + 1, bytes: max(bytes, 0))
        let data = try encoded(.dropped(drop, at: clock()))
        if essentialBytes + data.count > limits.essentialBytes { throw .full }
        try write(data, seq: drop.seq, to: .essential)
        lastSeq = drop.seq
        return drop
    }

    /// Journals how the agent ended, as the last entry. It is written even at the essential
    /// cap. Its `stderrTail` is cut to 16 KiB, so the entry always fits. A second call changes nothing.
    public mutating func finish(_ exit: AgentExit) throws(JournalFailure) {
        guard self.exit == nil else { return }
        let kept = AgentExit(
            status: exit.status, signal: exit.signal, reason: exit.reason,
            stderrTail: String(decoding: exit.stderrTail.utf8.prefix(AgentExit.maxStderrTail), as: UTF8.self),
            lost: exit.lost
        )
        let seq = lastSeq + 1
        try write(try encoded(.exit(kept, seq: seq, at: clock())), seq: seq, to: .essential)
        lastSeq = seq
        self.exit = kept
    }

    /// Every kept record and drop after `seq` (all of them for nil), oldest first, and the
    /// numbers up to `lastSeq` that are gone. Throws `.damaged` rather than serve a journal with a
    /// corrupt record or with more on disk than it may hold.
    public func records(after seq: Int64?) throws(JournalFailure) -> (records: [JournalRecord], gaps: [ClosedRange<Int64>], drops: [JournalDrop]) {
        let after = min(max(seq ?? 0, 0), lastSeq)
        let names = (pinned + segments).filter { $0.last > after }.map(\.file)
        let scan = try JournalScan.read(
            directory: directory, names: names, files: files, limits: limits, budget: JournalScan.budget(limits), tolerant: false
        )
        if let damaged = scan.corruptAt { throw .damaged(seq: damaged) }
        return scan.replay(after: after, through: lastSeq)
    }

    // MARK: - Compaction

    /// Keeps records 1 to `seq` (the handshake) through every checkpoint, by copying them
    /// into a file of their own. The pin only grows, and never passes `lastSeq`. When the
    /// copy cannot be written now, the next checkpoint tries again and until then keeps the
    /// segments that hold those records.
    public mutating func pin(through seq: Int64) {
        let wanted = min(seq, lastSeq)
        guard wanted > pinThrough else { return }
        pinThrough = wanted
        copyPinned()
    }

    /// Drops every whole segment whose records are all at or before `seq`, and returns the
    /// numbers that went. Pinned records stay. A segment that cannot be removed stays too,
    /// and so does the one with the last record while its number cannot be kept elsewhere.
    public mutating func checkpoint(through seq: Int64) -> [ClosedRange<Int64>] {
        guard exit == nil else { return [] }
        copyPinned()
        // While the pin has no complete copy, the segments that hold its records stay.
        let protected: Int64 = pinCopied < pinThrough ? pinThrough : 0
        let marked = seq < lastSeq || placeMark()
        var kept: [JournalSegment] = []
        var dropped: [[ClosedRange<Int64>]] = []
        for segment in segments {
            guard isDroppable(segment, through: seq, marked: marked, protected: protected),
                  (try? files.remove(url(segment.file))) != nil
            else {
                kept.append(segment)
                continue
            }
            dropped.append(segment.runs)
        }
        segments = kept
        active = active.filter { entry in kept.contains { $0.file == entry.value } }
        removeStalePinned()
        return SeqRanges.clipped(SeqRanges.merged(dropped), above: pinCopied)
    }

    /// A segment with records goes when all of them are at or before `seq`, unless it holds
    /// pinned records without a copy, or the last record without a mark. A file without
    /// records goes once a later number exists: its name no longer says anything.
    private func isDroppable(_ segment: JournalSegment, through seq: Int64, marked: Bool, protected: Int64) -> Bool {
        guard !segment.runs.isEmpty else { return segment.file.seq <= lastSeq }
        guard marked || segment.last < lastSeq else { return false }
        return segment.last <= seq && segment.file.seq > protected
    }

    /// Removes the pinned copies that a complete, newer one has replaced.
    private mutating func removeStalePinned() {
        let current = pinThrough
        guard pinCopied == current else { return }
        pinned = pinned.filter { $0.file.seq == current || (try? files.remove(url($0.file))) == nil }
    }

    /// Before the segment with the last record is dropped, an empty segment named after the
    /// next number is made. Its name is how a journal opened later knows where to go on.
    private mutating func placeMark() -> Bool {
        let mark = JournalFileName(stream: .essential, seq: lastSeq + 1)
        if segments.contains(where: { $0.file == mark }) { return true }
        guard (try? files.create(url(mark))) != nil else { return false }
        segments.append(JournalSegment(file: mark, runs: [], bytes: 0))
        active[.essential] = mark
        return true
    }

    /// Writes the pinned copy when it is behind the pin. The records come from the older
    /// copy and the segments, which are only dropped after the new copy is complete.
    private mutating func copyPinned() {
        let through = pinThrough
        guard pinCopied < through else { return }
        let target = JournalFileName(stream: .pinned, seq: through)
        let sources = (pinned + segments.filter { $0.file.seq <= through }).map(\.file)
        guard let scan = try? JournalScan.read(
            directory: directory, names: sources, files: files, limits: limits, budget: JournalScan.budget(limits), tolerant: false
        ), scan.corruptAt == nil else { return }
        let entries = scan.entries(through: through, at: clock())
        guard let lines = try? entries.map({ entry throws(JournalFailure) in try encoded(entry) }),
              (try? files.create(url(target))) != nil, (try? files.append(Data(lines.joined()), to: url(target))) != nil
        else { return }
        var runs: [ClosedRange<Int64>] = []
        for entry in entries { SeqRanges.append(entry.seq, to: &runs) }
        pinned = pinned.filter { $0.file != target } + [JournalSegment(file: target, runs: runs, bytes: lines.reduce(0) { $0 + $1.count })]
        pinCopied = through
        removeStalePinned()
    }

    /// Drops the oldest ephemeral segments while the ring is over its size. The segment
    /// still being written is never dropped.
    private mutating func trimEphemeral() {
        while ephemeralBytes > limits.ephemeralBytes,
              let index = segments.firstIndex(where: { $0.file.stream == .ephemeral && $0.file != active[.ephemeral] }),
              (try? files.remove(url(segments[index].file))) != nil {
            segments.remove(at: index)
        }
    }

    // MARK: - Writing

    private func url(_ file: JournalFileName) -> URL {
        directory.appendingPathComponent(file.name, isDirectory: false)
    }

    /// Ephemeral: an agent line without a write id that starts with one of the prefixes.
    private func stream(of record: JournalRecord) -> JournalStream {
        guard record.direction == .agentToHost, record.id == nil,
              ephemeralPrefixes.contains(where: { record.line.starts(with: $0) })
        else { return .essential }
        return .ephemeral
    }

    /// How far a record of this direction may pass the essential cap. The agent's output
    /// stops at the cap; what the host writes to the agent has one segment more.
    private func reserve(for direction: JournalRecord.Direction) -> Int {
        guard direction == .hostToAgent else { return 0 }
        return limits.segmentBytes
    }

    /// The entry as a line of the journal. An exit always fits: its text is cut before.
    private func encoded(_ entry: JournalEntry) throws(JournalFailure) -> Data {
        guard entry.lineBytes <= limits.maxLineBytes,
              let data = try? BrokerLine.encode(entry, maxBytes: BrokerLine.maxBytes(lineBytes: limits.maxLineBytes))
        else { throw .lineTooLarge(bytes: entry.lineBytes) }
        return data
    }

    /// Appends one encoded entry to its stream's segment, opening a new segment when the
    /// current one is full. After a failed append the segment may end in half a line, so it
    /// takes nothing more: the next entry starts a new file, and a reader skips the half.
    private mutating func write(_ data: Data, seq: Int64, to stream: JournalStream) throws(JournalFailure) {
        let index = try segment(for: stream, adding: data.count, at: seq)
        do {
            try files.append(data, to: url(segments[index].file))
        } catch {
            active[stream] = nil
            throw error
        }
        SeqRanges.append(seq, to: &segments[index].runs)
        segments[index].bytes += data.count
    }

    /// The index of the segment the next entry of `stream` goes to.
    private mutating func segment(for stream: JournalStream, adding bytes: Int, at seq: Int64) throws(JournalFailure) -> Int {
        if let index = segments.firstIndex(where: { $0.file == active[stream] }),
           segments[index].runs.isEmpty || segments[index].bytes + bytes <= segmentBytes(of: stream) {
            return index
        }
        let file = JournalFileName(stream: stream, seq: seq)
        try files.create(url(file))
        // A file of this name whose only write failed is now empty again, and this one.
        segments.removeAll { $0.file == file }
        segments.append(JournalSegment(file: file, runs: [], bytes: 0))
        active[stream] = file
        return segments.count - 1
    }

    /// Ephemeral segments are a quarter of the ring at most, so dropping one frees a part of it.
    private func segmentBytes(of stream: JournalStream) -> Int {
        guard stream == .ephemeral else { return limits.segmentBytes }
        return min(limits.segmentBytes, limits.ephemeralBytes / 4)
    }

    private mutating func remember(_ id: UUID?, at seq: Int64) {
        guard let id, writeIds[id] == nil else { return }
        writeIds[id] = seq
        writeOrder.append(id)
        if writeOrder.count > Self.maxWriteIds { writeIds[writeOrder.removeFirst()] = nil }
    }
}
