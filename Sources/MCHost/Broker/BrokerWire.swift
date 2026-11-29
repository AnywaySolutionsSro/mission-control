import Foundation

/// The versions of the host–broker wire this build speaks.
public enum BrokerProtocol {
    public static let supported: ClosedRange<Int> = 1...1
    /// The most versions a `hello` may offer.
    public static let maxOffered = 16
    /// The longest `refused` reason kept, in characters.
    public static let maxReasonLength = 256
    /// The longest grace a `stop` may ask for.
    public static let maxGraceMs = 600_000

    /// The highest version both sides speak.
    public static func negotiate(_ offered: [Int]) -> Int? {
        offered.filter(supported.contains).max()
    }

    /// A build name is 1 to 64 of `A-Z a-z 0-9 . _ + -`: it becomes part of a file name.
    public static func isBuild(_ build: String) -> Bool {
        let bytes = Array(build.utf8)
        return (1...64).contains(bytes.count) && bytes.allSatisfy(isBuildByte)
    }

    static func isBuildByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "+"), UInt8(ascii: "-"):
            true
        default:
            false
        }
    }
}

public enum BrokerLineError: Error, Equatable, Sendable {
    /// The line is longer than the caller allows.
    case tooLarge
    /// The line is not UTF-8, starts with a byte-order mark, or contains NUL.
    case invalidEncoding
    /// The value does not encode, or the line is not the JSON that was asked for.
    case malformed
}

/// JSON-lines framing between host and broker, and of the journal's files. It follows
/// `LineCodec`'s rules with two differences: the caller sets the bound, because one agent
/// line of 8 MiB must fit (`LineCodec` stops at 1 MiB), and a `Date` keeps its full precision,
/// because a `ProcessIdentity` only matches when its start time is exact.
public enum BrokerLine {
    /// Room for everything around the agent's line: the other fields, or an exit's stderr tail.
    public static let envelopeBytes = 128 << 10

    /// The bound for a line that carries one agent line of up to `lineBytes` (as Base64).
    public static func maxBytes(lineBytes: Int) -> Int {
        (lineBytes + 2) / 3 * 4 + envelopeBytes
    }

    /// Encodes `value` as compact JSON followed by a newline.
    public static func encode<T: Encodable>(_ value: T, maxBytes: Int) throws(BrokerLineError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(value) else { throw .malformed }
        data.append(UInt8(ascii: "\n"))
        guard data.count <= maxBytes else { throw .tooLarge }
        return data
    }

    private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Decodes one line (a trailing newline is allowed). The line must be BOM-less UTF-8
    /// without NUL bytes, so JSONDecoder never auto-detects UTF-16 or UTF-32.
    public static func decode<T: Decodable>(_ type: T.Type, from line: Data, maxBytes: Int) throws(BrokerLineError) -> T {
        guard line.count <= maxBytes else { throw .tooLarge }
        guard !line.starts(with: byteOrderMark), !line.contains(0), String(validating: line, as: UTF8.self) != nil else {
            throw .invalidEncoding
        }
        guard let value = try? JSONDecoder().decode(type, from: line) else { throw .malformed }
        return value
    }
}

/// Why a broker stopped reading its agent.
public enum BrokerDegradation: String, Codable, Sendable {
    case diskFull, journalFull, unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// The broker's answer to a `hello` it accepts.
public struct BrokerWelcome: Codable, Sendable, Equatable {
    public let `protocol`: Int
    public let build: String
    public let sessionId: String
    /// The agent's process, while it runs.
    public let agent: ProcessIdentity?
    /// The oldest record still kept; `lastSeq + 1` when none is.
    public let firstSeq: Int64
    public let lastSeq: Int64
    public let agentRunning: Bool

    public init(protocol: Int, build: String, sessionId: String, agent: ProcessIdentity?, firstSeq: Int64, lastSeq: Int64, agentRunning: Bool) {
        self.protocol = `protocol`
        self.build = build
        self.sessionId = sessionId
        self.agent = agent
        self.firstSeq = firstSeq
        self.lastSeq = lastSeq
        self.agentRunning = agentRunning
    }

    /// What a host may rely on: a version, a build name, a session id and sane numbers.
    var isValid: Bool {
        `protocol` >= 1 && BrokerProtocol.isBuild(build) && BrokerPaths.isSessionId(sessionId) && firstSeq >= 1 && lastSeq >= 0
    }
}

/// The name of a message: the one key of its JSON object.
enum BrokerWireKey: String, CodingKey {
    case hello, write, checkpoint, pin, closeInput, stop, ping
    case welcome, busy, unsupported, record, gap, dropped, written, refused, degraded, recovered, exited, pong
    case unknown
}

/// The fields inside a message.
enum BrokerWireField: String, CodingKey {
    case protocols, build, afterSeq, id, line, seq, graceMs, from, to, reason, exit, bytes
}

enum BrokerWire {
    typealias Fields = KeyedDecodingContainer<BrokerWireField>

    /// The message's name and fields. Nil when the object names no message this build knows.
    /// More than one known name is refused: the line would mean two things.
    static func open(_ decoder: any Decoder) throws -> (key: BrokerWireKey, container: KeyedDecodingContainer<BrokerWireKey>)? {
        let container = try decoder.container(keyedBy: BrokerWireKey.self)
        guard let key = container.allKeys.first else { return nil }
        try require(container.allKeys.count == 1, "one message per line", in: decoder)
        return (key, container)
    }

    /// A sequence number in `least...JournalFileName.maxSeq`: no journal goes beyond it.
    static func seq(_ fields: Fields, _ key: BrokerWireField = .seq, least: Int64, in decoder: any Decoder) throws -> Int64 {
        let seq = try fields.decode(Int64.self, forKey: key)
        try require(seq >= least && seq <= JournalFileName.maxSeq, "not a seq", in: decoder)
        return seq
    }

    static func require(_ holds: Bool, _ rule: String, in decoder: any Decoder) throws {
        guard holds else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: rule))
        }
    }

    /// Writes `{ "<key>": { … } }`; `fill` adds the fields.
    static func encode(_ key: BrokerWireKey, to encoder: any Encoder, fill: (inout KeyedEncodingContainer<BrokerWireField>) throws -> Void) throws {
        var container = encoder.container(keyedBy: BrokerWireKey.self)
        var fields = container.nestedContainer(keyedBy: BrokerWireField.self, forKey: key)
        try fill(&fields)
    }
}

/// What the host sends its session's broker.
public enum HostToBroker: Codable, Sendable, Equatable {
    /// The first message. `afterSeq` is the last record the host already has.
    case hello(protocols: [Int], build: String, afterSeq: Int64?)
    /// One line for the agent. A repeated `id` is written once.
    case write(id: UUID, line: Data)
    /// Nothing at or before `seq` is needed to restore the session.
    case checkpoint(seq: Int64)
    /// Records up to `seq` (the handshake) are never dropped.
    case pin(seq: Int64)
    case closeInput
    case stop(graceMs: Int)
    case ping
    /// A message from a later build.
    case unknown

    public init(from decoder: any Decoder) throws {
        guard let (key, container) = try BrokerWire.open(decoder) else {
            self = .unknown
            return
        }
        let fields = try container.nestedContainer(keyedBy: BrokerWireField.self, forKey: key)
        switch key {
        case .hello: self = try Self.decodeHello(fields, decoder)
        case .write: self = .write(id: try fields.decode(UUID.self, forKey: .id), line: try fields.decode(Data.self, forKey: .line))
        case .checkpoint: self = .checkpoint(seq: try BrokerWire.seq(fields, least: 0, in: decoder))
        case .pin: self = .pin(seq: try BrokerWire.seq(fields, least: 0, in: decoder))
        case .closeInput: self = .closeInput
        case .stop:
            let graceMs = try fields.decode(Int.self, forKey: .graceMs)
            try BrokerWire.require((0...BrokerProtocol.maxGraceMs).contains(graceMs), "grace out of range", in: decoder)
            self = .stop(graceMs: graceMs)
        case .ping: self = .ping
        default: self = .unknown
        }
    }

    private static func decodeHello(_ fields: BrokerWire.Fields, _ decoder: any Decoder) throws -> HostToBroker {
        let protocols = try fields.decode([Int].self, forKey: .protocols)
        let build = try fields.decode(String.self, forKey: .build)
        try BrokerWire.require(protocols.count <= BrokerProtocol.maxOffered, "too many protocols", in: decoder)
        try BrokerWire.require(BrokerProtocol.isBuild(build), "not a build name", in: decoder)
        guard fields.contains(.afterSeq) else { return .hello(protocols: protocols, build: build, afterSeq: nil) }
        return .hello(protocols: protocols, build: build, afterSeq: try BrokerWire.seq(fields, .afterSeq, least: 0, in: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .hello(let protocols, let build, let afterSeq):
            try BrokerWire.encode(.hello, to: encoder) {
                try $0.encode(protocols, forKey: .protocols)
                try $0.encode(build, forKey: .build)
                try $0.encodeIfPresent(afterSeq, forKey: .afterSeq)
            }
        case .write(let id, let line):
            try BrokerWire.encode(.write, to: encoder) {
                try $0.encode(id, forKey: .id)
                try $0.encode(line, forKey: .line)
            }
        case .checkpoint(let seq): try BrokerWire.encode(.checkpoint, to: encoder) { try $0.encode(seq, forKey: .seq) }
        case .pin(let seq): try BrokerWire.encode(.pin, to: encoder) { try $0.encode(seq, forKey: .seq) }
        case .closeInput: try BrokerWire.encode(.closeInput, to: encoder) { _ in }
        case .stop(let graceMs): try BrokerWire.encode(.stop, to: encoder) { try $0.encode(graceMs, forKey: .graceMs) }
        case .ping: try BrokerWire.encode(.ping, to: encoder) { _ in }
        case .unknown: try BrokerWire.encode(.unknown, to: encoder) { _ in }
        }
    }
}

/// What a broker sends the host that is attached to it.
public enum BrokerToHost: Codable, Sendable, Equatable {
    case welcome(BrokerWelcome)
    /// Another host is attached.
    case busy
    /// None of the offered versions is spoken; these are.
    case unsupported(protocols: [Int])
    case record(JournalRecord)
    /// The records `from...to` are no longer kept.
    case gap(from: Int64, to: Int64)
    /// The agent's line at this number was too long to keep: its content is gone.
    case dropped(JournalDrop)
    /// The write was journaled at `seq` and given to the agent.
    case written(id: UUID, seq: Int64)
    /// The write was not journaled and not given to the agent.
    case refused(id: UUID, reason: String)
    /// The broker stopped reading the agent because it cannot journal.
    case degraded(reason: BrokerDegradation)
    case recovered
    /// The agent is gone; `seq` is the exit's place in the journal.
    case exited(AgentExit, seq: Int64)
    case pong
    /// A message from a later build.
    case unknown

    public init(from decoder: any Decoder) throws {
        guard let (key, container) = try BrokerWire.open(decoder) else {
            self = .unknown
            return
        }
        switch key {
        case .welcome:
            let welcome = try container.decode(BrokerWelcome.self, forKey: .welcome)
            try BrokerWire.require(welcome.isValid, "not a welcome", in: decoder)
            self = .welcome(welcome)
        case .record:
            let record = try container.decode(JournalRecord.self, forKey: .record)
            try BrokerWire.require(record.seq >= 1 && record.seq <= JournalFileName.maxSeq, "not a seq", in: decoder)
            self = .record(record)
        default: self = try Self.plain(key, try container.nestedContainer(keyedBy: BrokerWireField.self, forKey: key), decoder)
        }
    }

    /// The messages whose fields are simple values.
    private static func plain(_ key: BrokerWireKey, _ fields: BrokerWire.Fields, _ decoder: any Decoder) throws -> BrokerToHost {
        switch key {
        case .busy: return .busy
        case .unsupported: return .unsupported(protocols: Array(try fields.decode([Int].self, forKey: .protocols).prefix(BrokerProtocol.maxOffered)))
        case .gap:
            let from = try BrokerWire.seq(fields, .from, least: 1, in: decoder)
            return .gap(from: from, to: try BrokerWire.seq(fields, .to, least: from, in: decoder))
        case .dropped:
            let bytes = try fields.decode(Int.self, forKey: .bytes)
            try BrokerWire.require(bytes >= 0, "negative length", in: decoder)
            return .dropped(JournalDrop(seq: try BrokerWire.seq(fields, least: 1, in: decoder), bytes: bytes))
        case .written: return .written(id: try fields.decode(UUID.self, forKey: .id), seq: try BrokerWire.seq(fields, least: 1, in: decoder))
        case .refused:
            let reason = try fields.decode(String.self, forKey: .reason)
            return .refused(id: try fields.decode(UUID.self, forKey: .id), reason: String(reason.prefix(BrokerProtocol.maxReasonLength)))
        case .degraded: return .degraded(reason: try fields.decode(BrokerDegradation.self, forKey: .reason))
        case .recovered: return .recovered
        case .exited: return .exited(try fields.decode(AgentExit.self, forKey: .exit), seq: try BrokerWire.seq(fields, least: 1, in: decoder))
        case .pong: return .pong
        default: return .unknown
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .welcome(let welcome):
            var container = encoder.container(keyedBy: BrokerWireKey.self)
            try container.encode(welcome, forKey: .welcome)
        case .record(let record):
            var container = encoder.container(keyedBy: BrokerWireKey.self)
            try container.encode(record, forKey: .record)
        case .busy: try BrokerWire.encode(.busy, to: encoder) { _ in }
        case .unsupported(let protocols): try BrokerWire.encode(.unsupported, to: encoder) { try $0.encode(protocols, forKey: .protocols) }
        case .gap(let from, let to):
            try BrokerWire.encode(.gap, to: encoder) {
                try $0.encode(from, forKey: .from)
                try $0.encode(to, forKey: .to)
            }
        case .dropped(let drop):
            try BrokerWire.encode(.dropped, to: encoder) {
                try $0.encode(drop.seq, forKey: .seq)
                try $0.encode(drop.bytes, forKey: .bytes)
            }
        case .written(let id, let seq): try encodeWrite(.written, id, to: encoder) { try $0.encode(seq, forKey: .seq) }
        case .refused(let id, let reason): try encodeWrite(.refused, id, to: encoder) { try $0.encode(reason, forKey: .reason) }
        case .degraded(let reason): try BrokerWire.encode(.degraded, to: encoder) { try $0.encode(reason, forKey: .reason) }
        case .recovered: try BrokerWire.encode(.recovered, to: encoder) { _ in }
        case .exited(let exit, let seq):
            try BrokerWire.encode(.exited, to: encoder) {
                try $0.encode(exit, forKey: .exit)
                try $0.encode(seq, forKey: .seq)
            }
        case .pong: try BrokerWire.encode(.pong, to: encoder) { _ in }
        case .unknown: try BrokerWire.encode(.unknown, to: encoder) { _ in }
        }
    }

    private func encodeWrite(
        _ key: BrokerWireKey, _ id: UUID, to encoder: any Encoder, rest: (inout KeyedEncodingContainer<BrokerWireField>) throws -> Void
    ) throws {
        try BrokerWire.encode(key, to: encoder) {
            try $0.encode(id, forKey: .id)
            try rest(&$0)
        }
    }
}
