import Foundation
import MCProtocol
@testable import MCHost

/// The path host → `mc-relay` → sshd → network → client as the host's writer sees it, on a
/// virtual clock (no sockets, no sleeping): a buffer that takes whatever the host writes
/// (sshd's channel window), a link that carries `bytesPerSecond` with `oneWayDelay`, and loss
/// as TCP shows it, a stall, never a missing byte. The client end runs the real `Pinger`:
/// its acknowledgements, its heartbeat and its silence rule.
struct DegradedLink {
    /// The spec's degraded link: 150 ms round trip and 1% loss, with the stall a lost segment
    /// costs that the review ruled realistic (225 ms; one round trip, 150 ms, is the floor).
    static let degraded = DegradedLink.degraded(stall: .milliseconds(225))

    /// The degraded link with another stall per lost segment, another seed or another
    /// compression ratio. The rate between stalls is set so that the net rate stays the
    /// 100 KB/s the audit estimates (§D), whatever the stall.
    static func degraded(stall: Duration, seed: UInt64 = 1, textCompression: Int = 3) -> DegradedLink {
        let stalledShare = 100_000.0 / Double(segmentBytes) * 0.01 * (stall / .seconds(1))
        var link = DegradedLink(bytesPerSecond: 100_000 / (1 - stalledShare), oneWayDelay: .milliseconds(75), lossPerSegment: 0.01)
        link.retransmitStall = stall
        link.seed = seed
        link.textCompression = textCompression
        return link
    }

    static let good = DegradedLink(bytesPerSecond: 10_000_000, oneWayDelay: .milliseconds(10), lossPerSegment: 0)
    /// A steady link for counting bytes: fast, no loss.
    static let steady = DegradedLink(rtt: .milliseconds(20), loss: 0, kbps: 10_000)

    /// The plan's form (N2): a round trip, a loss rate per segment and a rate in kilobits per
    /// second, with the default stall per lost segment.
    init(rtt: Duration, loss: Double, kbps: Int) {
        self.init(bytesPerSecond: Double(kbps) * 1_000 / 8, oneWayDelay: rtt / 2, lossPerSegment: loss)
    }

    init(bytesPerSecond: Double, oneWayDelay: Duration, lossPerSegment: Double) {
        self.bytesPerSecond = bytesPerSecond
        self.oneWayDelay = oneWayDelay
        self.lossPerSegment = lossPerSegment
    }

    static let step: Duration = .milliseconds(1)
    static let segmentBytes = 1_200
    static let textMark = Data("text ".utf8)

    var bytesPerSecond: Double
    var oneWayDelay: Duration
    var lossPerSegment: Double
    var retransmitStall: Duration = .milliseconds(225)
    /// What ssh's compression makes of the JSON stream. `ControlStreamCompressionTests`
    /// asserts at least 3; binary chunks (base64) are counted as they are.
    var textCompression = 3
    /// Which segments are lost: another seed, another run.
    var seed: UInt64 = 1
    /// What sshd takes from the host before the host's writes block.
    var intermediateBuffer = 2 * 1024 * 1024
    /// False for a client that predates acknowledgements: its pings carry plain counters.
    var clientAcknowledges = true
    /// False for an L1-era client: it acknowledges every 8 KiB and at the heartbeat only
    /// (no `ClientFeature.adaptiveAck`).
    var clientAdapts = true
    /// The client's heartbeat (`Heartbeat.default`).
    var heartbeat: Duration = .seconds(2)
    var silenceLimit: Duration = .seconds(6)
    /// Keeps every line the client received, in order (`Run.received`).
    var recordsLines = false

    /// One run: the scheduler under test, the lines the test feeds it and when each arrived.
    struct Run {
        var scheduler = OutboundScheduler()
        fileprivate(set) var now = ContinuousClock.now
        let start: ContinuousClock.Instant
        fileprivate var link: DegradedLink
        /// Lines in sshd: `left` counts the bytes the wire still has to carry.
        fileprivate var buffered: [(line: Data, left: Int, wire: Int)] = []
        fileprivate var bufferedBytes = 0
        fileprivate var credit = 0.0
        fileprivate var stalledUntil: ContinuousClock.Instant
        fileprivate var segmentProgress = 0
        fileprivate var random: UInt64
        fileprivate var toClient: [(at: ContinuousClock.Instant, line: Data)] = []
        fileprivate var partial: [(at: ContinuousClock.Instant, bytes: Int64)] = []
        fileprivate var carried: Int64 = 0
        fileprivate var clientBytes: Int64 = 0
        fileprivate var toHost: [(at: ContinuousClock.Instant, nonce: Int64)] = []
        fileprivate var pinger = Pinger()
        fileprivate var nextHeartbeat: ContinuousClock.Instant
        fileprivate var nextAckPoll: ContinuousClock.Instant
        fileprivate var lastPong: ContinuousClock.Instant
        /// When each line reached the client, by its bytes (tests use distinct lines).
        private(set) var arrivals: [Data: Duration] = [:]
        private(set) var delivered = 0
        private(set) var pongsDelivered = 0
        /// The longest the client went between two pongs.
        private(set) var longestPongGap: Duration = .zero
        /// True once the client's heartbeat found the link silent: it would reconnect.
        private(set) var declaredDead = false
        /// Every line but pongs, in the order the client received them (`recordsLines`).
        private(set) var received: [(at: Duration, line: Data)] = []

        fileprivate init(link: DegradedLink) {
            self.link = link
            start = now
            stalledUntil = now
            lastPong = now
            random = link.seed &* 0x9E37_79B9_7F4A_7C15 | 1
            nextHeartbeat = now + link.heartbeat
            nextAckPoll = now
            pinger.isEnabled = true
            pinger.acknowledges = link.clientAcknowledges
            pinger.adapts = link.clientAdapts
        }

        var elapsed: Duration { now - start }

        fileprivate mutating func connect() {
            ping()
            while !toHost.isEmpty { step() }
        }

        /// Moves the clock one step: acknowledgements land, the host writes what it may, the
        /// link carries what it can and the client counts what arrived.
        mutating func step() {
            now += DegradedLink.step
            while let ack = toHost.first, ack.at <= now {
                toHost.removeFirst()
                let received = LinkAck.received(in: ack.nonce)
                if let received {
                    scheduler.acknowledge(received, at: now)
                }
                // As `ClientWriter.answerPing`.
                if scheduler.answersPing(acknowledging: received != nil, at: now) {
                    scheduler.enqueuePong(Data("pong \(ack.nonce)\n".utf8))
                }
            }
            while bufferedBytes < link.intermediateBuffer, let line = scheduler.next() {
                let wire = DegradedLink.isText(line) ? max(line.count / link.textCompression, 1) : line.count
                buffered.append((line, wire, wire))
                bufferedBytes += line.count
            }
            carry()
            while let arrival = toClient.first, arrival.at <= now {
                toClient.removeFirst()
                receive(arrival.line)
            }
            while let progress = partial.first, progress.at <= now {
                partial.removeFirst()
                clientBytes = progress.bytes
            }
            if now >= nextHeartbeat {
                nextHeartbeat = now + link.heartbeat
                beat()
            } else if now >= nextAckPoll {
                // As `HostConnection.scheduleAckPoll`: what arrived, a line still arriving included.
                nextAckPoll = now + Pinger.ackPoll
                if pinger.owesAck(channelBytes: clientBytes) { ping() }
            }
        }

        private mutating func carry() {
            guard now >= stalledUntil else { return }
            credit = min(credit + link.bytesPerSecond * 0.001, link.bytesPerSecond)
            let before = carried
            while var head = buffered.first, credit >= 1 {
                let sent = min(head.left, Int(credit), DegradedLink.segmentBytes - segmentProgress)
                head.left -= sent
                credit -= Double(sent)
                carried += Int64(sent)
                segmentProgress += sent
                if head.left == 0 {
                    buffered.removeFirst()
                    bufferedBytes -= head.line.count
                    toClient.append((now + link.oneWayDelay, head.line))
                } else {
                    buffered[0] = head
                }
                guard segmentProgress == DegradedLink.segmentBytes else { continue }
                segmentProgress = 0
                if lost() {
                    stalledUntil = now + link.retransmitStall
                    credit = 0
                    break
                }
            }
            if buffered.isEmpty { credit = 0 }
            if carried > before { partial.append((now + link.oneWayDelay, carried)) }
        }

        /// A fixed pseudo-random sequence per seed, so a run loses the same segments each time.
        private mutating func lost() -> Bool {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(random >> 11) / Double(1 << 53) < link.lossPerSegment
        }

        private mutating func receive(_ line: Data) {
            let due = pinger.heard(lineBytes: line.count - 1, at: now)
            if line.starts(with: Data("pong ".utf8)) {
                pongsDelivered += 1
                longestPongGap = max(longestPongGap, now - lastPong)
                lastPong = now
            } else {
                arrivals[line] = now - start
                delivered += 1
                if link.recordsLines { received.append((now - start, line)) }
            }
            if due { ping() }
        }

        /// The client's heartbeat, as `HostConnection.runHeartbeat` does it: bytes of a line
        /// still arriving count, a silent link is dead, otherwise a ping goes out.
        private mutating func beat() {
            pinger.progress(bytes: clientBytes, at: now)
            if pinger.isSilent(for: link.silenceLimit, at: now) { declaredDead = true }
            ping()
        }

        private mutating func ping() {
            // As the real client: the channel's own byte count rides along (wire bytes here,
            // which for binary lines is what the host wrote).
            toHost.append((now + link.oneWayDelay, pinger.ping(at: now, channelBytes: clientBytes)))
        }
    }

    /// A run whose client has connected: like the real one it pings as soon as the snapshot
    /// is in, before it asks for anything, so the host knows whether it acknowledges.
    func run() -> Run {
        var run = Run(link: self)
        run.connect()
        return run
    }

    /// JSON as ssh compresses it: a marked test line, or a real message (`{…}`).
    static func isText(_ line: Data) -> Bool {
        line.starts(with: textMark) || line.first == UInt8(ascii: "{")
    }

    /// A line of `bytes` bytes, newline included, that no other `id` produces. `text` lines
    /// are JSON as ssh compresses it; others are binary chunks.
    static func line(_ id: Int, bytes: Int, text: Bool = false) -> Data {
        let head = (text ? textMark : Data()) + Data("line \(id) ".utf8)
        return head + Data(repeating: UInt8(ascii: "x"), count: max(bytes - head.count - 1, 0)) + Data("\n".utf8)
    }
}
