import Foundation
import MCProtocol
@testable import MCHost

/// The path host → `mc-relay` → sshd → network → client as the host's writer sees it, on a
/// virtual clock (no sockets, no sleeping): a buffer that takes whatever the host writes
/// (sshd's channel window), a link that carries `bytesPerSecond` with `oneWayDelay`, and loss
/// as TCP shows it, a stall, never a missing byte. The client end runs the real `Pinger`:
/// its acknowledgements, its heartbeat and its silence rule.
struct DegradedLink {
    /// The spec's degraded link: 150 ms round trip and 1% loss. A lost segment in a flowing
    /// stream is repaired by fast retransmit, about one round trip (150 ms). With that,
    /// 114 KB/s between stalls leaves the 100 KB/s the audit estimates (§D).
    static let degraded = DegradedLink(bytesPerSecond: 114_000, oneWayDelay: .milliseconds(75), lossPerSegment: 0.01)
    static let good = DegradedLink(bytesPerSecond: 10_000_000, oneWayDelay: .milliseconds(10), lossPerSegment: 0)

    static let step: Duration = .milliseconds(1)
    static let segmentBytes = 1_200
    /// What ssh's compression makes of the JSON stream. `ControlStreamCompressionTests`
    /// asserts at least this ratio; binary chunks (base64) are counted as they are.
    static let textCompression = 3
    static let textMark = Data("text ".utf8)

    var bytesPerSecond: Double
    var oneWayDelay: Duration
    var lossPerSegment: Double
    var retransmitStall: Duration = .milliseconds(150)
    /// Which segments are lost: another seed, another run.
    var seed: UInt64 = 1
    /// What sshd takes from the host before the host's writes block.
    var intermediateBuffer = 2 * 1024 * 1024
    /// False for a client that predates acknowledgements: its pings carry plain counters.
    var clientAcknowledges = true
    /// The client's heartbeat (`Heartbeat.default`).
    var heartbeat: Duration = .seconds(2)
    var silenceLimit: Duration = .seconds(6)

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
        fileprivate var lastPong: ContinuousClock.Instant
        /// When each line reached the client, by its bytes (tests use distinct lines).
        private(set) var arrivals: [Data: Duration] = [:]
        private(set) var delivered = 0
        private(set) var pongsDelivered = 0
        /// The longest the client went between two pongs.
        private(set) var longestPongGap: Duration = .zero
        /// True once the client's heartbeat found the link silent: it would reconnect.
        private(set) var declaredDead = false

        fileprivate init(link: DegradedLink) {
            self.link = link
            start = now
            stalledUntil = now
            lastPong = now
            random = link.seed &* 0x9E37_79B9_7F4A_7C15 | 1
            nextHeartbeat = now + link.heartbeat
            pinger.isEnabled = true
            pinger.acknowledges = link.clientAcknowledges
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
                if let received = LinkAck.received(in: ack.nonce) {
                    scheduler.acknowledge(received, at: now)
                }
                scheduler.enqueuePong(Data("pong \(ack.nonce)\n".utf8))
            }
            while bufferedBytes < link.intermediateBuffer, let line = scheduler.next() {
                let wire = line.starts(with: DegradedLink.textMark) ? max(line.count / DegradedLink.textCompression, 1) : line.count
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
            toHost.append((now + link.oneWayDelay, pinger.ping(at: now)))
        }
    }

    /// A run whose client has connected: like the real one it pings as soon as the snapshot
    /// is in, before it asks for anything, so the host knows whether it acknowledges.
    func run() -> Run {
        var run = Run(link: self)
        run.connect()
        return run
    }

    /// A line of `bytes` bytes, newline included, that no other `id` produces. `text` lines
    /// are JSON as ssh compresses it; others are binary chunks.
    static func line(_ id: Int, bytes: Int, text: Bool = false) -> Data {
        let head = (text ? textMark : Data()) + Data("line \(id) ".utf8)
        return head + Data(repeating: UInt8(ascii: "x"), count: max(bytes - head.count - 1, 0)) + Data("\n".utf8)
    }
}
