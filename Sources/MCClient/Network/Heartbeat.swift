import Foundation
import MCProtocol

/// How the client keeps proof that the link works.
///
/// It pings every `interval`. Anything from the host proves the link, not only a pong: a
/// line, or bytes of a long line still arriving. A link silent for `silenceLimit` is dead,
/// which is noticed at the next beat, so a dead link is found within
/// `silenceLimit + interval`.
public struct Heartbeat: Sendable, Equatable {
    /// For a host that announces `HostFeature.linkAck`: it answers a ping at once, whatever
    /// else it is doing. A dead link is found within 8 s (6 s of silence, checked every 2 s).
    public static let `default` = Heartbeat(
        interval: .seconds(2), silenceLimit: .seconds(6), probeTimeout: .seconds(2), helloTimeout: .seconds(12))
    /// For an older host, which answers a ping in turn, behind a slow request: the limits
    /// it was built for (a ping every 15 s, dead after 30 s of silence).
    public static let legacy = Heartbeat(
        interval: .seconds(15), silenceLimit: .seconds(30), probeTimeout: .seconds(3), helloTimeout: .seconds(12))

    /// Time between pings.
    public let interval: Duration
    /// Silence from the host after which the link is declared dead.
    public let silenceLimit: Duration
    /// How long `HostConnection.checkNow()` waits for anything from the host after its ping.
    public let probeTimeout: Duration
    /// How long a new channel may deliver nothing at all. ssh's own `ConnectTimeout` covers
    /// only the TCP connect, not a hung master or key exchange.
    public let helloTimeout: Duration

    public init(interval: Duration, silenceLimit: Duration, probeTimeout: Duration, helloTimeout: Duration = .seconds(12)) {
        self.interval = interval
        self.silenceLimit = silenceLimit
        self.probeTimeout = probeTimeout
        self.helloTimeout = helloTimeout
    }
}

extension HostConnection {
    /// Turns the heartbeat on for the live link, as the host's snapshot allows: none for a
    /// host that does not answer pings, the old limits for one that answers them in turn,
    /// and the fast limits with acknowledgements for one that announces `linkAck`. With
    /// those the first ping goes out at once: it tells the host that this client
    /// acknowledges what it receives, before the client asks for anything large.
    /// Restarting keeps one heartbeat per connection.
    func startHeartbeat(features: Set<HostFeature>?, on channel: any ByteChannel) {
        pinger.isEnabled = features?.contains(.ping) == true
        pinger.acknowledges = pinger.isEnabled && features?.contains(.linkAck) == true
        timing = pinger.acknowledges ? heartbeat : legacyHeartbeat
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard pinger.isEnabled else { return }
        if pinger.acknowledges { sendPing() }
        let current = generation
        heartbeatTask = Task { await self.runHeartbeat(on: channel, generation: current) }
    }

    func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        probeTask?.cancel()
        probeTask = nil
        helloTask?.cancel()
        helloTask = nil
    }

    /// Whether bytes arrived since the last look: a long line on a slow link is not silence.
    private func noteProgress(on channel: any ByteChannel) -> Bool {
        pinger.progress(bytes: channel.bytesReceived, at: now())
    }

    private func runHeartbeat(on channel: any ByteChannel, generation current: Int) async {
        while (try? await tick(timing.interval)) != nil, !Task.isCancelled, generation == current {
            _ = noteProgress(on: channel)
            guard !pinger.isSilent(for: timing.silenceLimit, at: now()) else {
                await closeDeadChannel()
                return
            }
            sendPing()
        }
    }

    /// Gives the channel being opened `helloTimeout` to deliver something.
    func startHelloDeadline(on channel: any ByteChannel) {
        let current = generation
        helloTask = Task {
            guard (try? await self.tick(self.heartbeat.helloTimeout)) != nil else { return }
            await self.expireHello(on: channel, generation: current)
        }
    }

    /// A channel that delivered nothing since the deadline was set is dead. One whose first
    /// line (the snapshot, up to 1 MiB) is still arriving gets another deadline.
    func expireHello(on channel: any ByteChannel, generation current: Int) async {
        guard generation == current, liveChannel == nil else { return }
        if noteProgress(on: channel) {
            startHelloDeadline(on: channel)
        } else {
            await closeDeadChannel()
        }
    }

    /// Pings now and declares the link dead unless the host says something (anything, even
    /// part of a line) within the timeout.
    func probe(on channel: any ByteChannel) {
        _ = noteProgress(on: channel)
        sendPing()
        let current = generation
        let heard = pinger.linesHeard
        probeTask?.cancel()
        probeTask = Task {
            guard (try? await self.tick(self.timing.probeTimeout)) != nil else { return }
            await self.expireProbe(on: channel, heardBefore: heard, generation: current)
        }
    }

    private func expireProbe(on channel: any ByteChannel, heardBefore heard: Int, generation current: Int) async {
        guard generation == current, pinger.linesHeard == heard, !noteProgress(on: channel) else { return }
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
