import Foundation

/// End-to-end flow control on the control channel, carried by the heartbeat.
///
/// Between the host and a laptop sit `mc-relay`, sshd and the network, and sshd alone buffers
/// megabytes. A host that only sees its socket drain cannot know how much is still on the
/// way, so the client says how many bytes it has received: the count rides in the nonce of
/// its `ClientMessage.ping`. A host that does not know this echoes the nonce as before, and
/// a host that does never keeps more than a window of unacknowledged bytes on the way.
///
/// Both sides must know: a host announces `HostFeature.linkAck`, and only then does a client
/// send these nonces.
///
/// The nonce: bit 62 marks it, the next 50 bits are the bytes received on this connection
/// (every line plus its newline), and the low 12 bits tell two pings apart. An older
/// client's nonces are small counters, so they never carry the mark.
public enum LinkAck {
    /// A client acknowledges whenever this many bytes arrived since its last ping. The
    /// host's smallest window is a multiple of it, so a host that waits for an
    /// acknowledgement is always owed one.
    public static let ackEveryBytes = 8 * 1024
    /// The smallest step a client acknowledges in, on the slowest link (`ReceiveCounter.step`).
    public static let minimumAckBytes = 256

    static let mark: Int64 = 1 << 62
    static let sequenceBits: Int64 = 12
    static let sequenceMask: Int64 = (1 << sequenceBits) - 1
    static let receivedMask: Int64 = (1 << 50) - 1

    /// The nonce of a ping that acknowledges `received` bytes.
    public static func nonce(received: Int64, sequence: Int64) -> Int64 {
        mark | ((max(received, 0) & receivedMask) << sequenceBits) | (sequence & sequenceMask)
    }

    /// The bytes a ping's nonce acknowledges, or nil for an older client's plain counter.
    public static func received(in nonce: Int64) -> Int64? {
        guard nonce > 0, nonce & mark != 0 else { return nil }
        return (nonce & ~mark) >> sequenceBits
    }
}

/// The client's half: counts what arrived and says when an acknowledgement is due.
///
/// The step is `LinkAck.ackEveryBytes` until the client has measured the link, then what
/// arrives in `ackHorizon` at the best rate of the last `ratesKept` samples, between
/// `LinkAck.minimumAckBytes` and `ackEveryBytes`. On a slow link the host keeps less than
/// 16 KiB on the way (`FlowWindow.admissionBytes`), and is owed an acknowledgement within a
/// tenth of a second instead of waiting for the heartbeat.
public struct ReceiveCounter: Sendable, Equatable {
    public static let ackHorizon = 0.1
    static let sampleInterval: Duration = .milliseconds(200)
    static let ratesKept = 5

    /// Bytes received on this connection, newlines included.
    public private(set) var received: Int64 = 0
    /// Bytes after which an acknowledgement is due.
    public private(set) var step = LinkAck.ackEveryBytes
    /// Bytes of whole lines received and not yet acknowledged.
    public var unacknowledged: Int64 { max(received - acknowledged, 0) }

    /// Bytes not yet acknowledged, counting those of a line still arriving: the channel has
    /// read `channelBytes` in all.
    public func owed(channelBytes: Int64) -> Int64 {
        max(received, channelBytes) - acknowledged
    }
    private var acknowledged: Int64 = 0
    private var sequence: Int64 = 0
    private var markedAt: ContinuousClock.Instant?
    private var markedBytes: Int64 = 0
    private var rates: [Double] = []

    public init() {}

    /// Counts one line (given without its newline). True when an acknowledgement is due.
    public mutating func receive(lineBytes: Int) -> Bool {
        received += Int64(lineBytes) + 1
        return received - acknowledged >= Int64(step)
    }

    /// `receive(lineBytes:)`, measuring the link's rate at `now` to size the step.
    public mutating func receive(lineBytes: Int, at now: ContinuousClock.Instant) -> Bool {
        received += Int64(lineBytes) + 1
        measure(at: now)
        return received - acknowledged >= Int64(step)
    }

    /// One sample per `sampleInterval`. A gap of over five intervals (the link was idle) is
    /// no sample: it says nothing about what the link carries.
    private mutating func measure(at now: ContinuousClock.Instant) {
        guard let start = markedAt else {
            markedAt = now
            markedBytes = received
            return
        }
        let elapsed = now - start
        guard elapsed >= Self.sampleInterval else { return }
        if elapsed <= Self.sampleInterval * 5 {
            rates.append(Double(received - markedBytes) / (elapsed / .seconds(1)))
            rates = Array(rates.suffix(Self.ratesKept))
        }
        markedAt = now
        markedBytes = received
        if let best = rates.max() {
            step = min(max(Int(best * Self.ackHorizon), LinkAck.minimumAckBytes), LinkAck.ackEveryBytes)
        }
    }

    /// The nonce of the next ping, which acknowledges everything received so far:
    /// the lines counted here, or `channelBytes` when that is more. The channel's own count
    /// includes the bytes of a line still arriving, so a long line on a slow link shows as
    /// progress to the host and is not mistaken for a stalled window.
    public mutating func acknowledge(channelBytes: Int64 = 0) -> Int64 {
        acknowledged = max(received, channelBytes)
        sequence += 1
        return LinkAck.nonce(received: max(received, channelBytes), sequence: sequence)
    }
}

/// The liveness bookkeeping of one connection, on the client: what was heard and when, the
/// ping that is out, and the acknowledgement the next ping carries.
public struct Pinger: Sendable {
    /// Pings go out only to a host that announced it answers them.
    public var isEnabled = false
    /// Whether pings acknowledge received bytes: only for a host that announced
    /// `HostFeature.linkAck`. Otherwise nonces are plain counters.
    public var acknowledges = false
    /// Whether the step follows the link and owed bytes are acknowledged every `ackPoll`:
    /// only with a host that announced `HostFeature.adaptiveAck` (and to it, the client
    /// announced `ClientFeature.adaptiveAck`). False, as with an older host: every
    /// `LinkAck.ackEveryBytes`, and at the heartbeat.
    public var adapts = false
    /// The newest ping sent and not yet answered, and when it was sent.
    public private(set) var outstanding: (nonce: Int64, sentAt: ContinuousClock.Instant)?
    /// When the host was last heard: a line, or bytes of one still arriving.
    public private(set) var lastHeard: ContinuousClock.Instant?
    /// How many lines the host has sent.
    public private(set) var linesHeard = 0
    /// Bytes of an unfinished line count as life only this many at a time: a link that
    /// delivers less within the silence limit (a byte now and then) is as good as dead.
    public static let progressFloorBytes: Int64 = 2 * 1024
    /// While at least `LinkAck.minimumAckBytes` arrived unacknowledged, counting the bytes of a
    /// line still arriving, the client acknowledges every `ackPoll` (`owesAck`), not only when
    /// a whole line made a step: a host that keeps less than a second of a slow link on the way
    /// (`FlowWindow.admissionBytes`) then sends its next piece while this one arrives, and
    /// never waits for the heartbeat. A pong is less than that and never calls for a ping.
    public static let ackPoll: Duration = .milliseconds(100)
    /// The channel's byte count at the last look (`progress`), and at the last time it
    /// counted as life.
    public private(set) var bytesSeen: Int64 = 0
    private var bytesCredited: Int64 = 0
    private var counter = ReceiveCounter()
    private var plainNonce: Int64 = 0

    public init() {}

    /// Notes a line of `lineBytes` (newline aside) from the host. True when enough arrived
    /// since the last ping that an acknowledgement is due now.
    public mutating func heard(lineBytes: Int, at time: ContinuousClock.Instant) -> Bool {
        lastHeard = time
        linesHeard += 1
        let due = adapts ? counter.receive(lineBytes: lineBytes, at: time) : counter.receive(lineBytes: lineBytes)
        return due && acknowledges
    }

    /// Notes how many bytes the channel has read in all. Once `progressFloorBytes` more have
    /// arrived than at the last time this counted, the host is being heard, even in the
    /// middle of a long line: true, and `lastHeard` moves. Less is not proof of life.
    @discardableResult
    public mutating func progress(bytes: Int64, at time: ContinuousClock.Instant) -> Bool {
        bytesSeen = max(bytesSeen, bytes)
        guard bytes - bytesCredited >= Self.progressFloorBytes else { return false }
        bytesCredited = bytes
        lastHeard = time
        return true
    }

    /// Bytes received and not yet acknowledged (always 0 without acknowledgements).
    public var unacknowledged: Int64 { acknowledges ? counter.unacknowledged : 0 }

    /// Bytes after which an acknowledgement is due (`ReceiveCounter.step`).
    public var step: Int { counter.step }

    /// At least `LinkAck.minimumAckBytes` are unacknowledged, counting the bytes of a line
    /// still arriving (the channel has read `channelBytes` in all). Only for a client that
    /// adapts and acknowledges.
    public func owesAck(channelBytes: Int64) -> Bool {
        adapts && acknowledges && counter.owed(channelBytes: channelBytes) >= Int64(LinkAck.minimumAckBytes)
    }

    /// Whether the host has been silent for `limit`.
    public func isSilent(for limit: Duration, at time: ContinuousClock.Instant) -> Bool {
        lastHeard.map { time - $0 >= limit } ?? false
    }

    /// Records a ping sent at `time` and returns its nonce. `channelBytes` is the channel's
    /// own count of bytes read, which an acknowledging nonce carries when it is ahead of
    /// the lines counted (a line is still arriving).
    public mutating func ping(at time: ContinuousClock.Instant, channelBytes: Int64 = 0) -> Int64 {
        plainNonce += 1
        let nonce = acknowledges ? counter.acknowledge(channelBytes: channelBytes) : plainNonce
        outstanding = (nonce, time)
        return nonce
    }

    /// The round-trip time when `nonce` answers the newest ping; nil for a late answer.
    public mutating func answer(_ nonce: Int64, at time: ContinuousClock.Instant) -> Duration? {
        guard let sent = outstanding, sent.nonce == nonce else { return nil }
        outstanding = nil
        return time - sent.sentAt
    }
}
