import Foundation
import MCProtocol

/// How the client keeps proof that the link works.
///
/// It pings every `interval`. A line from the host proves the link, not only a pong, and
/// so do bytes of a long line still arriving, when at least `Pinger.progressFloorBytes` of
/// them came (a byte now and then does not). A link silent for `silenceLimit` is dead, which
/// is noticed at the next beat, so a dead link is found within `silenceLimit + interval`.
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
    /// How long a new channel may deliver nothing. ssh's own `ConnectTimeout` covers only
    /// the TCP connect, not a hung master or key exchange. While the first line is still
    /// arriving the deadline is renewed, up to `helloLimit` in all.
    public let helloTimeout: Duration
    /// The longest a new channel may take to deliver its first line, however it trickles.
    public let helloLimit: Duration

    public init(
        interval: Duration, silenceLimit: Duration, probeTimeout: Duration, helloTimeout: Duration = .seconds(12),
        helloLimit: Duration = .seconds(60)
    ) {
        self.interval = interval
        self.silenceLimit = silenceLimit
        self.probeTimeout = probeTimeout
        self.helloTimeout = helloTimeout
        self.helloLimit = helloLimit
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
        pinger.adapts = pinger.acknowledges && features?.contains(.adaptiveAck) == true
        timing = pinger.acknowledges ? heartbeat : legacyHeartbeat
        heartbeatTask?.cancel()
        heartbeatTask = nil
        guard pinger.isEnabled else { return }
        if pinger.acknowledges { sendPing(on: channel) }
        let current = generation
        heartbeatTask = Task { await self.runHeartbeat(on: channel, generation: current) }
    }

    func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        ackPollTask?.cancel()
        ackPollTask = nil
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
            sendPing(on: channel)
        }
    }

    /// Gives the channel being opened `helloTimeout` to deliver something. `since` is when
    /// the channel was opened (nil: now).
    func startHelloDeadline(on channel: any ByteChannel, since opened: ContinuousClock.Instant? = nil) {
        let current = generation
        let opened = opened ?? now()
        helloTask = Task {
            guard (try? await self.tick(self.heartbeat.helloTimeout)) != nil else { return }
            await self.expireHello(on: channel, since: opened, generation: current)
        }
    }

    /// A channel that delivered too little since the deadline was set is dead. One whose
    /// first line (the snapshot, up to 1 MiB) is still arriving gets another deadline, but
    /// never more than `helloLimit` in all.
    func expireHello(on channel: any ByteChannel, since opened: ContinuousClock.Instant, generation current: Int) async {
        guard generation == current, liveChannel == nil else { return }
        if noteProgress(on: channel), now() - opened < heartbeat.helloLimit {
            startHelloDeadline(on: channel, since: opened)
        } else {
            await closeDeadChannel()
        }
    }

    /// Pings now and declares the link dead unless the host is heard after this moment and
    /// within the timeout: a line, or enough of one still arriving.
    func probe(on channel: any ByteChannel) {
        // What arrived before the probe is settled now, so it cannot answer the probe later.
        _ = noteProgress(on: channel)
        sendPing(on: channel)
        let current = generation
        let (heard, started) = (pinger.linesHeard, now())
        probeTask?.cancel()
        probeTask = Task {
            guard (try? await self.tick(self.timing.probeTimeout)) != nil else { return }
            await self.expireProbe(on: channel, heardBefore: heard, since: started, generation: current)
        }
    }

    private func expireProbe(
        on channel: any ByteChannel, heardBefore heard: Int, since started: ContinuousClock.Instant, generation current: Int
    ) async {
        guard generation == current, pinger.linesHeard == heard else { return }
        _ = noteProgress(on: channel)
        // `lastHeard` is set whenever anything was heard; here a line was heard before.
        guard pinger.lastHeard.map({ $0 <= started }) != false else { return }
        await closeDeadChannel()
    }

    /// While bytes are owed (`Pinger.owesAck`, counting a line still arriving), acknowledges
    /// them every `Pinger.ackPoll`. One poll at a time; it ends at the first look that finds
    /// less than `LinkAck.minimumAckBytes` owed, so an idle link has none, and a pong (less
    /// than that) never starts one. At most one ping per `ackPoll`.
    func scheduleAckPoll(on channel: any ByteChannel) {
        guard pinger.owesAck(channelBytes: channel.bytesReceived), ackPollTask == nil else { return }
        let current = generation
        ackPollTask = Task {
            while (try? await self.tick(Pinger.ackPoll)) != nil {
                guard self.ackPollStep(on: channel, generation: current) else { return }
            }
        }
    }

    /// True while the poll goes on.
    private func ackPollStep(on channel: any ByteChannel, generation current: Int) -> Bool {
        guard generation == current, pinger.owesAck(channelBytes: channel.bytesReceived) else {
            ackPollTask = nil
            return false
        }
        sendPing(on: channel)
        return true
    }

    /// Queues a ping ahead of everything else. It acknowledges what `channel` has read,
    /// the bytes of an unfinished line included. A write that fails ends the link
    /// (`writeFailed`).
    func sendPing(on channel: any ByteChannel) {
        try? enqueue(.ping(nonce: pinger.ping(at: now(), channelBytes: channel.bytesReceived)))
    }

    func receivedPong(_ nonce: Int64) {
        if let roundTrip = pinger.answer(nonce, at: now()) {
            latencySink.yield(roundTrip)
        }
    }
}
