import Foundation
import MCProtocol
@testable import MCHost

/// The path host → `mc-relay` → sshd → network → client as the host's writer sees it, on a
/// virtual clock (no sockets, no sleeping): a buffer that takes whatever the host writes (sshd's
/// channel window), a link that carries `bytesPerSecond` with `oneWayDelay`, and loss as TCP
/// shows it, a stall, never a missing byte. The client end runs the real `ReceiveCounter`.
struct DegradedLink {
    /// The spec's degraded link: 150 ms round trip and 1% loss. With a 300 ms stall for each
    /// lost segment, 133 KB/s between stalls leaves the 100 KB/s the audit estimates (§D).
    static let degraded = DegradedLink(bytesPerSecond: 133_000, oneWayDelay: .milliseconds(75), lossPerSegment: 0.01)
    static let good = DegradedLink(bytesPerSecond: 10_000_000, oneWayDelay: .milliseconds(10), lossPerSegment: 0)

    static let step: Duration = .milliseconds(1)
    static let segmentBytes = 1_200
    static let retransmitStall: Duration = .milliseconds(300)

    var bytesPerSecond: Double
    var oneWayDelay: Duration
    var lossPerSegment: Double
    /// What sshd takes from the host before the host's writes block.
    var intermediateBuffer = 2 * 1024 * 1024
    /// False for a client that predates acknowledgements: its pings carry plain counters.
    var clientAcknowledges = true
    /// The client's heartbeat, which acknowledges whatever the byte rule left over.
    var heartbeat: Duration = .seconds(2)

    struct Line {
        let id: Int
        let data: Data
    }

    /// One run: the scheduler under test, the lines the test feeds it and when each arrived.
    struct Run {
        var scheduler = OutboundScheduler()
        fileprivate(set) var now = ContinuousClock.now
        let start: ContinuousClock.Instant
        fileprivate var link: DegradedLink
        fileprivate var buffered: [(line: Data, left: Int)] = []
        fileprivate var bufferedBytes = 0
        fileprivate var credit = 0.0
        fileprivate var stalledUntil: ContinuousClock.Instant
        fileprivate var segmentProgress = 0
        fileprivate var random: UInt64 = 0x9E37_79B9_7F4A_7C15
        fileprivate var toClient: [(at: ContinuousClock.Instant, line: Data)] = []
        fileprivate var toHost: [(at: ContinuousClock.Instant, nonce: Int64)] = []
        fileprivate var counter = ReceiveCounter()
        fileprivate var plainNonce: Int64 = 0
        fileprivate var nextHeartbeat: ContinuousClock.Instant
        /// When each line reached the client, by its bytes (tests use distinct lines).
        private(set) var arrivals: [Data: Duration] = [:]
        private(set) var delivered = 0
        private(set) var pongsDelivered = 0

        fileprivate init(link: DegradedLink) {
            self.link = link
            start = now
            stalledUntil = now
            nextHeartbeat = now + link.heartbeat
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
                buffered.append((line, line.count))
                bufferedBytes += line.count
            }
            carry()
            while let arrival = toClient.first, arrival.at <= now {
                toClient.removeFirst()
                receive(arrival.line)
            }
            if now >= nextHeartbeat {
                nextHeartbeat = now + link.heartbeat
                ping()
            }
        }

        private mutating func carry() {
            guard now >= stalledUntil else { return }
            credit = min(credit + link.bytesPerSecond * 0.001, link.bytesPerSecond)
            while var head = buffered.first, credit >= 1 {
                let sent = min(head.left, Int(credit), DegradedLink.segmentBytes - segmentProgress)
                head.left -= sent
                credit -= Double(sent)
                bufferedBytes -= sent
                segmentProgress += sent
                if head.left == 0 {
                    buffered.removeFirst()
                    toClient.append((now + link.oneWayDelay, head.line))
                } else {
                    buffered[0] = head
                }
                guard segmentProgress == DegradedLink.segmentBytes else { continue }
                segmentProgress = 0
                if lost() {
                    stalledUntil = now + DegradedLink.retransmitStall
                    credit = 0
                    return
                }
            }
            if buffered.isEmpty { credit = 0 }
        }

        /// A fixed pseudo-random sequence, so every run loses the same segments.
        private mutating func lost() -> Bool {
            random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(random >> 11) / Double(1 << 53) < link.lossPerSegment
        }

        private mutating func receive(_ line: Data) {
            if line.starts(with: Data("pong ".utf8)) {
                pongsDelivered += 1
            } else {
                arrivals[line] = now - start
                delivered += 1
            }
            if counter.receive(lineBytes: line.count - 1), link.clientAcknowledges { ping() }
        }

        private mutating func ping() {
            plainNonce += 1
            let nonce = link.clientAcknowledges ? counter.acknowledge() : plainNonce
            toHost.append((now + link.oneWayDelay, nonce))
        }
    }

    /// A run whose client has connected: like the real one it pings as soon as the snapshot
    /// is in, before it asks for anything, so the host knows whether it acknowledges.
    func run() -> Run {
        var run = Run(link: self)
        run.connect()
        return run
    }

    /// A line of `bytes` bytes, newline included, that no other `id` produces.
    static func line(_ id: Int, bytes: Int) -> Data {
        let head = Data("line \(id) ".utf8)
        return head + Data(repeating: UInt8(ascii: "x"), count: max(bytes - head.count - 1, 0)) + Data("\n".utf8)
    }
}
