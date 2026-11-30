import Foundation
import MCProtocol
import MCSocket

/// The control socket the app connects to (directly on the Studio, through ssh and `mc-relay`
/// from the laptop). Each line is a `ClientMessage`; `hello` starts the event stream, a
/// snapshot first. Replies to other messages go to the requesting connection only.
public final class ControlServer: Sendable {
    /// Decision details are cut to this many UTF-8 bytes ("…" included) when a line is too large.
    static let shrunkDetailBytes = 256 + "…".utf8.count
    /// The detail of every decision when even shortened details do not fit.
    static let droppedDetail = "(detail too large)"
    /// The answer to a well-formed message this host does not know.
    static let unsupportedMessage = "unsupported message"
    /// The answer to a relay hello from a process that is not `mc-relay`; the connection ends.
    static let relayRefused = "relay hello refused"
    /// The answer to a request that found its lane full. The link stays.
    static let tooManyRequests = "too many requests"

    private let server: UnixSocketServer

    /// `health` serves `watchHealth`; without it the host answers that health is not available.
    /// `ports` serves `watchPorts`; without it the host answers that ports are not available
    /// (the app passes `engine.makePortWatcher(runner:)`, which runs `ps` and `lsof`). `relay` says which
    /// connections may announce a device (`RelayPeerCheck`): by default none.
    public init(
        engine: HostEngine, path: String, health: HealthMonitor? = nil, ports: PortWatcher? = nil,
        relay: RelayPeerCheck = .nobody, limits: Limits = Limits()
    ) throws {
        server = try UnixSocketServer(path: path, idleTimeout: nil) { connection in
            await Self.serve(connection, engine: engine, health: health, ports: ports, relay: relay, limits: limits)
        }
    }

    public func start() throws {
        try server.start()
    }

    public func stop() {
        server.stop()
    }

    /// What bounds one connection.
    public struct Limits: Sendable {
        /// How long a laptop that has pinged may stay silent before its connection is
        /// dropped. A client pings every few seconds (`Heartbeat`), so this much silence
        /// means it is gone without closing: it slept or lost its network.
        public var silentClient: Duration = .seconds(30)
        /// How long a laptop may stay silent before its first ping (Z3 M-11): one that
        /// vanished between `relayHello` and that ping lets go of its slot after this. Longer
        /// than `silentClient`, so a client slow to start its heartbeat is not cut off.
        public var silentBeforePing: Duration = .seconds(120)
        /// How long a write to a laptop may make no progress. The same laptop, seen from
        /// the other side: `mc-relay` stops taking bytes when sshd cannot deliver them.
        public var stalledWrite: Duration = .seconds(30)
        /// Requests one lane holds, and the bytes of their lines together (`RequestLanes`).
        public var requestsPerLane = 256
        public var requestBytesPerLane = 4 * 1024 * 1024

        public init() {}
    }

    /// Serves one connection; its timeline, supervisor, health and port watches end with it.
    ///
    /// The loop only reads: a ping is answered at once, every other request is handed to
    /// `RequestLanes`, and everything written goes through one `ClientWriter`. So a ping, a
    /// decision or an interrupt is read and handled while a large reply is still going out.
    static func serve(
        _ connection: LineConnection, engine: HostEngine, health: HealthMonitor? = nil, ports: PortWatcher? = nil,
        relay: RelayPeerCheck = .nobody, limits: Limits = Limits()
    ) async {
        // What this client is sent later than a reply: timeline pushes and supervisor
        // updates. A client that falls behind it is disconnected. Its id names this
        // connection everywhere else too: port watches, artifact downloads and rate limits.
        let outbox = ClientOutbox()
        let writer = ClientWriter(
            write: { try await connection.write($0) }, log: engine.log,
            pushBacklog: { outbox.notePushBacklog($0) }, hangUp: { await connection.close() })
        let writing = Task {
            await writer.run()
            // A failed write, or the end: the client reconnects and starts from a snapshot.
            await connection.close()
        }
        let pushing = Task { await forward(outbox.messages, to: writer) }
        let laneLimits = RequestLane.Limits(requests: limits.requestsPerLane, bytes: limits.requestBytesPerLane)
        let lanes = RequestLanes(limits: laneLimits) { message, isInteractive in
            if let ports, await ports.intercept(message, client: outbox.id, writer: writer) { return }
            for answer in await engine.handle(message, client: outbox) {
                // An error names the request it answers (`HostErrors.swift`).
                let reply = answer.answering(message)
                // What a person waits for never waits for the client to take output.
                let queued = isInteractive ? await writer.push(reply, lane: reply.pushLane(.interactive)) : await writer.send(reply)
                guard queued else { return }
            }
        }
        var link = Link(
            connection: connection, engine: engine, relay: relay, writer: writer, outbox: outbox, lanes: lanes,
            watch: HealthWatch(monitor: health, writer: writer), limits: limits)
        while link.lastWord == nil, let line = try? await connection.readLine() {
            if let message = await decode(line, writer: writer, link: &link) {
                await link.receive(message, bytes: line.count)
            }
            link.isFirstLine = false
        }
        if let lastWord = link.lastWord {
            await writer.finish(with: lastWord)
            await writing.value
        }
        link.subscription?.cancel()
        link.watch.stop()
        outbox.finish()
        pushing.cancel()
        await writer.close()
        await connection.close()
        await lanes.shutdown()
        await engine.clientGone(outbox.id)
        await ports?.drop(client: outbox.id)
        await engine.clientDisconnected(outbox.id)
    }

    /// One connection as `serve` sees it between lines.
    private struct Link {
        let connection: LineConnection
        let engine: HostEngine
        let relay: RelayPeerCheck
        let writer: ClientWriter
        let outbox: ClientOutbox
        let lanes: RequestLanes
        let watch: HealthWatch
        let limits: Limits
        /// Only a connection's first line may say who is connecting: `mc-relay` writes it
        /// before any byte from the client, so the client behind it cannot. And only
        /// `mc-relay` itself may write it: any other local process claiming to be a device
        /// (to hide a later intrusion, or to flood alerts) is cut off.
        var isFirstLine = true
        /// True once `mc-relay` announced this connection: its client is on another Mac.
        var isRemote = false
        var pinged = false
        var subscription: Task<Void, Never>?
        /// Set when the connection must end: the reason, written before it closes.
        var lastWord: ServerMessage?

        /// Handles one message without waiting for the client to take anything.
        mutating func receive(_ message: ClientMessage, bytes: Int) async {
            switch message {
            case .relayHello(let address, let keyFingerprint, let presenceKey) where isFirstLine:
                guard relay.admits(connection) else {
                    await engine.refusedRelayHello()
                    lastWord = .error(ControlServer.relayRefused)
                    return
                }
                await engine.noteClient(address: address, keyFingerprint: keyFingerprint)
                // A laptop: its sensitive requests need proofs from the key its line names
                // (a key that does not parse is no key: those requests are refused).
                outbox.setPresence(.remote(key: presenceKey.flatMap(PresenceKeyText.decode)))
                isRemote = true
                // A laptop may stop taking bytes without closing: a write stuck that long ends it.
                await connection.setSendTimeout(limits.stalledWrite)
                // Nor may it vanish before its first ping and hold its slot.
                await connection.setReceiveTimeout(limits.silentBeforePing)
            case .ping(let nonce):
                await writer.answerPing(nonce)
                // From its first ping on, a laptop that goes silent is gone. The Studio's own
                // window shares this Mac: its socket closes when it does.
                if isRemote, !pinged {
                    pinged = true
                    await connection.setReceiveTimeout(limits.silentClient)
                }
            case .watchHealth, .unwatchHealth:
                await watch.handle(message)
            case .hello(let cursor, _, let features):
                guard subscription == nil else {
                    await writer.offer(.error("already subscribed"))
                    return
                }
                // What the client can show decides what it may approve (`notesRefusal`).
                outbox.setFeatures(ClientFeature.named(in: features))
                if ClientFeature.named(in: features).contains(.structuredErrors) {
                    await writer.useStructuredErrors()
                }
                if ClientFeature.named(in: features).contains(.lineParts) {
                    await writer.useLineParts()
                }
                if ClientFeature.named(in: features).contains(.adaptiveAck) {
                    await writer.useAdaptiveAck()
                }
                let stream = await engine.subscribe(from: cursor, remote: isRemote, features: ClientFeature.named(in: features))
                let writer = writer
                subscription = Task { await ControlServer.forward(stream, to: writer) }
            default:
                // Packing a bundle can take minutes: it must not hold up its lane.
                if message.answersInBackground {
                    let lanes = lanes
                    Task { await lanes.slow.handleNow(message) }
                } else if await lanes.submit(message, bytes: bytes) == .full {
                    // Never wait here: this loop is the only way the client's
                    // acknowledgements arrive, and the lane's replies may need them to leave.
                    // The request is refused; the client and its link are fine.
                    await writer.offer(ServerMessage.error(ControlServer.tooManyRequests).answering(message), lane: .interactive)
                }
            }
        }
    }

    /// The line as a message, or nil when there is nothing to handle: an invalid line ends
    /// the connection (`lastWord`), a newer client's unknown message is answered and skipped.
    private static func decode(_ line: Data, writer: ClientWriter, link: inout Link) async -> ClientMessage? {
        do {
            guard let message = try LineCodec.decodeKnown(ClientMessage.self, from: line) else {
                await writer.offer(.error(unsupportedMessage))
                return nil
            }
            return message
        } catch {
            link.lastWord = .error("invalid message")
            return nil
        }
    }

    /// Sends a stream to the client in order, without ever waiting for the client: the
    /// stream is drained as it fills, and a client whose lane overflows is cut off at once
    /// (`ClientWriter.push`), so it reconnects and starts again from a snapshot. The
    /// connection also ends when the stream does.
    private static func forward(_ stream: AsyncStream<ServerMessage>, to writer: ClientWriter) async {
        var messages = stream.makeAsyncIterator()
        while let message = await messages.next(), await writer.push(message, lane: message.pushLane(.push)) {}
        await writer.close()
    }

    /// The message as one line within `LineCodec.maxLineBytes`. A line that is too large is
    /// encoded again with every decision's detail shortened, and then with every decision
    /// bare: its detail dropped and its question, plan, form and notes with it. So a large
    /// snapshot never stops a client from connecting. A decision that lost any of that is
    /// marked truncated: its card offers no Approve. `nil` only when even that is too large.
    static func encode(_ message: ServerMessage) -> Data? {
        let attempts: [@Sendable (DecisionRecord) -> DecisionRecord] = [
            { $0 },
            { $0.withDetail(Headline.truncate($0.detail, maxBytes: shrunkDetailBytes)) },
            { $0.bare(detail: droppedDetail) },
        ]
        for transform in attempts {
            if let data = try? LineCodec.encode(message.mappingDecisions(transform)) { return data }
        }
        return nil
    }
}

extension ServerMessage {
    /// The same message with `transform` applied to every decision it carries.
    func mappingDecisions(_ transform: (DecisionRecord) -> DecisionRecord) -> ServerMessage {
        guard case .event(let seq, let event) = self else { return self }
        switch event {
        case .snapshot(let sessions, let pending, let resolved, let version):
            return .event(seq: seq, .snapshot(
                sessions: sessions, pending: pending.map(transform), resolved: resolved.map(transform), protocolVersion: version))
        case .decisionCreated(let record):
            return .event(seq: seq, .decisionCreated(transform(record)))
        case .decisionResolved(let record):
            return .event(seq: seq, .decisionResolved(transform(record)))
        case .sessionUpdated, .sessionRemoved, .usage, .clientConnected, .unknown:
            return self
        }
    }
}

extension DecisionRecord {
    /// The record with `detail` replaced. Everything else the card shows travels with it:
    /// the question, the form, the session scope and the notes (a record sent without its
    /// notes would offer Approve for less than the request asks). A changed detail is marked
    /// truncated, so the card never offers Approve for a request the user cannot see in
    /// full, and it drops the plan, which is the same text as the detail.
    func withDetail(_ newDetail: String) -> DecisionRecord {
        let changed = newDetail != detail
        return DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline,
            detail: newDetail, status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt,
            decidedAt: decidedAt, ruleReason: ruleReason, detailTruncated: detailTruncated || changed,
            question: question, plan: changed ? nil : plan, form: form, offersSessionScope: offersSessionScope,
            notes: notes)
    }

    /// The record with nothing but what names it: `detail` in place of its own, and no
    /// question, plan, form, notes or session scope. Always marked truncated: what is left
    /// can be denied, never approved.
    func bare(detail: String) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline, detail: detail,
            status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt, decidedAt: decidedAt,
            ruleReason: ruleReason, detailTruncated: true)
    }

    /// A resolved record as a snapshot lists it: no detail, plan, form or question.
    /// "Decided for you" shows none of them, and they must never push a pending record's
    /// detail over the line cap. Its notes stay: they are short, and say what was decided.
    func summarized() -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline, detail: "",
            status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt, decidedAt: decidedAt,
            ruleReason: ruleReason, detailTruncated: detailTruncated || !detail.isEmpty, notes: notes)
    }
}
