import Foundation

/// One line a session's broker journaled: what the agent wrote (`in`) or what was written
/// to the agent (`out`). `line` is the agent's own bytes, untrusted and never parsed here.
public struct JournalRecord: Sendable, Equatable, Codable {
    public enum Direction: String, Sendable, Codable {
        case agentToHost = "in"
        case hostToAgent = "out"
    }

    /// Its place in the session's journal: 1 for the first record, growing by one.
    public let seq: Int64
    public let direction: Direction
    /// When it was journaled, to the millisecond (what the journal stores).
    public let at: Date
    /// The write's id (`out` only), which makes a repeated write harmless.
    public let id: UUID?
    public let line: Data

    public init(seq: Int64, direction: Direction, at: Date, id: UUID?, line: Data) {
        self.seq = seq
        self.direction = direction
        self.at = Date(timeIntervalSince1970: Double(Self.milliseconds(at)) / 1_000)
        self.id = id
        self.line = line
    }

    /// Milliseconds since 1970; 0 for a date that is not a number.
    static func milliseconds(_ date: Date) -> Int64 {
        Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case seq
        case direction = "dir"
        case at, id, line
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(Int64.self, forKey: .seq)
        direction = try container.decode(Direction.self, forKey: .direction)
        at = Date(timeIntervalSince1970: Double(try container.decode(Int64.self, forKey: .at)) / 1_000)
        id = try container.decodeIfPresent(UUID.self, forKey: .id)
        line = try container.decode(Data.self, forKey: .line)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seq, forKey: .seq)
        try container.encode(direction, forKey: .direction)
        try container.encode(Self.milliseconds(at), forKey: .at)
        try container.encodeIfPresent(id, forKey: .id)
        try container.encode(line, forKey: .line)
    }
}

/// A line of the agent that was too long to keep: it has a place in the journal, and its
/// content is gone. A driver that waits for an answer the line may have held fails that wait.
public struct JournalDrop: Sendable, Equatable {
    public let seq: Int64
    /// How long the line was.
    public let bytes: Int

    public init(seq: Int64, bytes: Int) {
        self.seq = seq
        self.bytes = bytes
    }
}

/// What a transport that attached to a running (or finished) agent knows of its past.
public struct TransportReplay: Sendable, Equatable {
    /// Every retained record, oldest first.
    public let records: [JournalRecord]
    /// The sequence numbers that are no longer there: dropped by compaction, or lost.
    public let gaps: [ClosedRange<Int64>]
    /// The agent's lines that were too long to keep, oldest first. Their numbers are not gaps.
    public let drops: [JournalDrop]
    /// How the agent ended, when it has.
    public let exit: AgentExit?

    public init(records: [JournalRecord], gaps: [ClosedRange<Int64>], drops: [JournalDrop] = [], exit: AgentExit?) {
        self.records = records
        self.gaps = gaps
        self.drops = drops
        self.exit = exit
    }
}

/// A transport that can attach to an agent that is already running.
public protocol ReplayingTransport: AgentTransport {
    /// Non-nil when this transport attached to an agent that was already running: every
    /// retained record, oldest first. The live stream then continues after the last one.
    func replay() async -> TransportReplay?
}

/// An exit is journaled and sent between broker and host. An unknown `reason` does not decode.
extension AgentExit: Codable {
    /// The longest `stderrTail` kept: in bytes when journaled, in characters when decoded.
    static let maxStderrTail = 16_384

    enum CodingKeys: String, CodingKey {
        case status, signal, reason, stderrTail, lost
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .reason)
        guard let reason = Reason(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .reason, in: container, debugDescription: "unknown exit reason")
        }
        self.init(
            status: try container.decodeIfPresent(Int32.self, forKey: .status),
            signal: try container.decodeIfPresent(Int32.self, forKey: .signal),
            reason: reason,
            stderrTail: String(try container.decode(String.self, forKey: .stderrTail).prefix(Self.maxStderrTail)),
            lost: try container.decodeIfPresent(Int.self, forKey: .lost) ?? 0
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(signal, forKey: .signal)
        try container.encode(reason.rawValue, forKey: .reason)
        try container.encode(stderrTail, forKey: .stderrTail)
        // Written only when lines were lost: an exit without any reads as it always did.
        if lost > 0 { try container.encode(lost, forKey: .lost) }
    }
}
