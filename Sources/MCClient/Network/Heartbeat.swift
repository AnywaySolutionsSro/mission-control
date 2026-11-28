import Foundation
import MCProtocol

/// How often the client pings the host, and when silence means the link is dead.
public struct Heartbeat: Sendable, Equatable {
    public static let `default` = Heartbeat(interval: .seconds(15), missedLimit: 2, probeTimeout: .seconds(3))

    /// Time between pings.
    public let interval: Duration
    /// Consecutive unanswered pings after which the link is declared dead.
    public let missedLimit: Int
    /// How long `HostConnection.checkNow()` waits for its ping's answer.
    public let probeTimeout: Duration

    public init(interval: Duration, missedLimit: Int, probeTimeout: Duration) {
        self.interval = interval
        self.missedLimit = max(missedLimit, 1)
        self.probeTimeout = probeTimeout
    }
}

/// The ping bookkeeping of one connection.
struct Pinger {
    /// Pings go out only to a host that announced it answers them.
    var isEnabled = false
    private(set) var nextNonce: Int64 = 1
    /// The newest ping sent and not yet answered, and when it was sent.
    private(set) var outstanding: (nonce: Int64, sentAt: ContinuousClock.Instant)?
    /// Heartbeats in a row that found the previous ping unanswered.
    private(set) var missed = 0

    /// A heartbeat: counts the previous ping as missed if it is still unanswered. Returns
    /// false when the link must be declared dead.
    mutating func beat(limit: Int) -> Bool {
        if outstanding != nil {
            missed += 1
        }
        return missed < limit
    }

    /// Records a ping sent at `time` and returns its nonce.
    mutating func send(at time: ContinuousClock.Instant) -> Int64 {
        let nonce = nextNonce
        nextNonce += 1
        outstanding = (nonce, time)
        return nonce
    }

    /// Any answer proves the link alive. Returns the round-trip time when `nonce` answers
    /// the newest ping.
    mutating func answer(_ nonce: Int64, at time: ContinuousClock.Instant) -> Duration? {
        missed = 0
        guard let sent = outstanding, sent.nonce == nonce else { return nil }
        outstanding = nil
        return time - sent.sentAt
    }

    /// Whether the ping `nonce` is still the unanswered newest one.
    func isOutstanding(_ nonce: Int64) -> Bool {
        outstanding?.nonce == nonce
    }
}

extension HostConnection {
    /// Turns the heartbeat on for the live link (each snapshot says whether the host
    /// answers pings). Restarting keeps one heartbeat per connection.
    func startHeartbeat(enabled: Bool) {
        pinger.isEnabled = enabled
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard enabled else { return }
        let current = generation
        heartbeatTask = Task { await self.runHeartbeat(generation: current) }
    }

    func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        probeTask?.cancel()
        probeTask = nil
    }

    private func runHeartbeat(generation current: Int) async {
        while (try? await tick(heartbeat.interval)) != nil, !Task.isCancelled, generation == current {
            guard pinger.beat(limit: heartbeat.missedLimit) else {
                await closeDeadChannel()
                return
            }
            await sendPing()
        }
    }

    /// Pings now and declares the link dead unless the answer comes within the timeout.
    func probe() async {
        guard let nonce = await sendPing() else { return }
        let current = generation
        probeTask?.cancel()
        probeTask = Task {
            guard (try? await self.tick(self.heartbeat.probeTimeout)) != nil else { return }
            await self.expireProbe(nonce, generation: current)
        }
    }

    private func expireProbe(_ nonce: Int64, generation current: Int) async {
        guard generation == current, pinger.isOutstanding(nonce) else { return }
        await closeDeadChannel()
    }

    /// Sends a ping on the live link; a failed write means the link is dead. Returns the
    /// ping's nonce, or nil when it could not be sent.
    @discardableResult
    private func sendPing() async -> Int64? {
        let nonce = pinger.send(at: now())
        do {
            try await send(.ping(nonce: nonce))
            return nonce
        } catch {
            await closeDeadChannel()
            return nil
        }
    }

    func receivedPong(_ nonce: Int64) {
        if let roundTrip = pinger.answer(nonce, at: now()) {
            latencySink.yield(roundTrip)
        }
    }
}
