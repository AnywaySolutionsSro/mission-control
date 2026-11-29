import Foundation
import MCProtocol

/// How the client keeps proof that the link works.
///
/// It pings every `interval`. Any line from the host proves the link, not only a pong: a
/// slow link that still delivers is alive. A link silent for `silenceLimit` is dead, which
/// is noticed at the next beat, so a dead link is found within `silenceLimit + interval`.
public struct Heartbeat: Sendable, Equatable {
    /// A dead link is found within 8 s (6 s of silence, checked every 2 s).
    public static let `default` = Heartbeat(
        interval: .seconds(2), silenceLimit: .seconds(6), probeTimeout: .seconds(2), helloTimeout: .seconds(12))

    /// Time between pings.
    public let interval: Duration
    /// Silence from the host after which the link is declared dead.
    public let silenceLimit: Duration
    /// How long `HostConnection.checkNow()` waits for any line after its ping.
    public let probeTimeout: Duration
    /// How long a new channel may take to deliver the host's first line. ssh's own
    /// `ConnectTimeout` covers only the TCP connect, not a hung master or key exchange.
    public let helloTimeout: Duration

    public init(interval: Duration, silenceLimit: Duration, probeTimeout: Duration, helloTimeout: Duration = .seconds(12)) {
        self.interval = interval
        self.silenceLimit = silenceLimit
        self.probeTimeout = probeTimeout
        self.helloTimeout = helloTimeout
    }
}

/// The liveness bookkeeping of one connection.
struct Pinger {
    /// Pings go out only to a host that announced it answers them.
    var isEnabled = false
    /// The newest ping sent and not yet answered, and when it was sent.
    private(set) var outstanding: (nonce: Int64, sentAt: ContinuousClock.Instant)?
    /// When the host was last heard, and how many lines it has sent.
    private(set) var lastHeard: ContinuousClock.Instant?
    private(set) var linesHeard = 0
    private var counter = ReceiveCounter()

    /// Notes a line of `lineBytes` (newline aside) from the host. True when enough arrived
    /// since the last ping that an acknowledgement is due now (`LinkAck`).
    mutating func heard(lineBytes: Int, at time: ContinuousClock.Instant) -> Bool {
        lastHeard = time
        linesHeard += 1
        return counter.receive(lineBytes: lineBytes)
    }

    /// Whether the host has been silent for `limit`.
    func isSilent(for limit: Duration, at time: ContinuousClock.Instant) -> Bool {
        lastHeard.map { time - $0 >= limit } ?? false
    }

    /// Records a ping sent at `time` and returns its nonce, which acknowledges everything
    /// received so far.
    mutating func ping(at time: ContinuousClock.Instant) -> Int64 {
        let nonce = counter.acknowledge()
        outstanding = (nonce, time)
        return nonce
    }

    /// The round-trip time when `nonce` answers the newest ping; nil for a late answer.
    mutating func answer(_ nonce: Int64, at time: ContinuousClock.Instant) -> Duration? {
        guard let sent = outstanding, sent.nonce == nonce else { return nil }
        outstanding = nil
        return time - sent.sentAt
    }
}

extension HostConnection {
    /// Turns the heartbeat on for the live link (each snapshot says whether the host
    /// answers pings). The first ping goes out at once: it tells the host that this client
    /// acknowledges what it receives, before the client asks for anything large.
    /// Restarting keeps one heartbeat per connection.
    func startHeartbeat(enabled: Bool) {
        pinger.isEnabled = enabled
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard enabled else { return }
        sendPing()
        let current = generation
        heartbeatTask = Task { await self.runHeartbeat(generation: current) }
    }

    func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        probeTask?.cancel()
        probeTask = nil
        helloTask?.cancel()
        helloTask = nil
    }

    private func runHeartbeat(generation current: Int) async {
        while (try? await tick(heartbeat.interval)) != nil, !Task.isCancelled, generation == current {
            guard !pinger.isSilent(for: heartbeat.silenceLimit, at: now()) else {
                await closeDeadChannel()
                return
            }
            sendPing()
        }
    }

    /// Gives the channel being opened `helloTimeout` to deliver the host's first line.
    func startHelloDeadline() {
        let current = generation
        helloTask = Task {
            guard (try? await self.tick(self.heartbeat.helloTimeout)) != nil else { return }
            await self.expireHello(generation: current)
        }
    }

    func expireHello(generation current: Int) async {
        guard generation == current, liveChannel == nil else { return }
        await closeDeadChannel()
    }

    /// Pings now and declares the link dead unless the host says something (anything)
    /// within the timeout.
    func probe() {
        sendPing()
        let current = generation
        let heard = pinger.linesHeard
        probeTask?.cancel()
        probeTask = Task {
            guard (try? await self.tick(self.heartbeat.probeTimeout)) != nil else { return }
            await self.expireProbe(heardBefore: heard, generation: current)
        }
    }

    private func expireProbe(heardBefore heard: Int, generation current: Int) async {
        guard generation == current, pinger.linesHeard == heard else { return }
        await closeDeadChannel()
    }

    /// Queues a ping ahead of everything else. A write that fails ends the link
    /// (`writeFailed`).
    func sendPing() {
        try? enqueue(.ping(nonce: pinger.ping(at: now())))
    }

    func receivedPong(_ nonce: Int64) {
        if let roundTrip = pinger.answer(nonce, at: now()) {
            latencySink.yield(roundTrip)
        }
    }
}
