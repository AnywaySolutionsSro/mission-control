import Foundation
import MCProtocol

/// One `claude -p` stream-json process, driven through an `AgentTransport` (spec §4.2, §13).
///
/// - **Handshake.** `start()` sends `initialize` and waits for its reply. The CLI must be
///   2.1.332 or newer, and the account must be a subscription of Anthropic's own
///   (`apiProvider` `firstParty` with a `subscriptionType`), or the process is stopped.
/// - **Every `system/init`** must say `apiKeySource: "none"`, must not report bypass in a
///   session that was not launched in bypass, and the first must name the conversation that
///   was launched. Otherwise the process is stopped at once and every later call throws.
/// - **Approvals** go out only as the answer to a request the live process sent and that is
///   still open, once (`ClaudeSession+Approvals.swift`).
/// - **Requests** of Octopod's each have a deadline on the injected clock. A timeout fails
///   that call and never ends the session.
/// - **Bounded.** Events wait in an `AgentEventQueue`; while it is full no line is read.
///
/// Every line of the process is untrusted. Logs name ids, counts and codes, never its text.
public actor ClaudeSession: AgentSession {
    enum Phase: Sendable, Equatable {
        case idle, starting, running, ended
    }

    /// `versionUnsupported`'s "supported" text.
    static let supportedVersions = "\(ClaudeLaunch.minimumVersion) or newer"
    static let unknownVersion = "unknown"
    /// `account.apiProvider` of a login with Anthropic itself.
    static let firstPartyProvider = "firstParty"
    static let bypassModeValue = ClaudeLaunch.modeValue(.bypass)
    /// How long `stop()` waits for an interrupted turn to end, and what it gives the process
    /// to exit after its input closed.
    static let stopWait: Duration = .seconds(5)
    static let stopGrace: Duration = .seconds(5)
    /// Events that may wait for the consumer before the session stops reading lines.
    static let maxQueuedEvents = 4_096
    /// Distinct line kinds counted for the log; further kinds are counted together.
    static let maxCountedKinds = 32
    static let otherKinds = "other"
    static let maxTick: Duration = .milliseconds(100)
    static let minTick: Duration = .milliseconds(1)
    /// How the process "ended" when the transport never ran it, or lost it without saying how.
    static let lostExit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")
    /// `AgentNotice.warning` codes, not text for a reader.
    static let unanswerableRequestWarning = "unanswerable-request"
    static let unsupportedRequestWarning = "unsupported-request"
    static let modeSwitchWarning = "mode-switch-failed"

    public nonisolated let events: AsyncStream<AgentEvent>

    let spec: AgentLaunchSpec
    let transport: any AgentTransport
    let clock: @Sendable () -> Date
    let requestTimeout: Duration
    let log: @Sendable (String) -> Void
    nonisolated let queue: AgentEventQueue
    let sent: ClaudeSentMessages
    /// How often the deadlines are checked against the clock.
    let tick: Duration

    var mapper: ClaudeEventMapper
    var correlator = ControlCorrelator()
    var phase = Phase.idle
    /// Why the session was stopped for good. Every later call throws it.
    var failure: AgentFailure?
    var open: [String: OpenRequest] = [:]
    /// Open requests whose answer is being written.
    var answering: Set<String> = []
    /// A message was sent while idle and its turn has not begun.
    var awaitingTurn = false
    var watchdog: Task<Void, Never>?
    private var sawInit = false
    private var exit: AgentExit?
    private var pump: Task<Void, Never>?
    private var stopping: Task<AgentExit, Never>?
    private var counts: [String: Int] = [:]

    /// `clock` is what request deadlines are measured on. `log` gets ids, counts and codes.
    public init(
        spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
        requestTimeout: Duration = .seconds(30), log: @escaping @Sendable (String) -> Void
    ) {
        self.spec = spec
        self.transport = transport
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.log = log
        tick = min(max(requestTimeout / 8, Self.minTick), Self.maxTick)
        let queue = AgentEventQueue(limit: Self.maxQueuedEvents)
        let sent = ClaudeSentMessages()
        self.queue = queue
        self.sent = sent
        mapper = ClaudeEventMapper(sessionId: spec.sessionId) { sent.contains($0) }
        // A consumer that cancels takes the process with it.
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: {
            queue.abandon()
            Task { _ = await transport.stop(grace: Self.stopGrace) }
        })
    }

    /// A session over a transport made for `spec`: the launch line of `ClaudeLaunch`, and an
    /// environment scrubbed of every API key (`AgentEnvironment.scrubbed`) whatever the
    /// caller passed. Throws `launchFailed` when a value of `spec` is unsafe.
    public static func make(
        spec: AgentLaunchSpec, makeTransport: @Sendable (TransportSpec) -> any AgentTransport,
        clock: @escaping @Sendable () -> Date, requestTimeout: Duration = .seconds(30),
        log: @escaping @Sendable (String) -> Void
    ) throws(AgentFailure) -> ClaudeSession {
        let launch = try ClaudeLaunch.transportSpec(spec)
        let scrubbed = TransportSpec(
            executable: launch.executable, arguments: launch.arguments,
            environment: AgentEnvironment.scrubbed(launch.environment, path: nil), workingDirectory: launch.workingDirectory)
        return ClaudeSession(
            spec: spec, transport: makeTransport(scrubbed), clock: clock, requestTimeout: requestTimeout, log: log)
    }

    // MARK: Start

    /// Spawns the process and completes the handshake, then emits `ready` (not for a fork,
    /// whose conversation id only its first `system/init` names) and `catalog`. On any
    /// failure the process is stopped before this throws.
    public func start() async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            note("launch failed")
            ended(Self.lostExit)
            throw .launchFailed("spawn")
        }
        pump = Task { await self.run(lines) }
        let shaken: Handshake
        do {
            shaken = try await handshake()
        } catch {
            if error == .apiKeyInUse { failure = error }
            note("handshake failed: \(Self.code(of: error))")
            await halt(interruptFirst: false, grace: .zero)
            throw error
        }
        phase = .running
        announce(shaken)
    }

    /// An `initialize` reply that passed every check.
    private struct Handshake {
        let reply: ClaudeInitializeReply
        let version: AgentVersion
        let mode: PermissionMode
    }

    /// `initialize` and what its reply must say. The checks run in this order: the reply is
    /// readable, the version is supported, the account is a subscription, the mode is one
    /// the launch could have produced.
    private func handshake() async throws(AgentFailure) -> Handshake {
        let raw: JSONValue
        do {
            raw = try await control(.initialize)
        } catch {
            throw failure ?? .handshakeFailed(Self.code(of: error))
        }
        guard phase == .starting, let reply = ClaudeInitializeReply(raw) else { throw .handshakeFailed("unreadable reply") }
        guard let version = reply.version.flatMap(AgentVersion.parse) else {
            throw .versionUnsupported(found: Self.unknownVersion, supported: Self.supportedVersions)
        }
        guard version >= ClaudeLaunch.minimumVersion else {
            throw .versionUnsupported(found: version.description, supported: Self.supportedVersions)
        }
        guard reply.apiProvider == Self.firstPartyProvider, reply.subscription != nil else { throw .apiKeyInUse }
        guard let mode = Self.mode(reply.permissionMode, launched: spec.mode) else {
            throw .handshakeFailed("unexpected permission mode")
        }
        return Handshake(reply: reply, version: version, mode: mode)
    }

    /// The mode a reply reports. `nil` when it names one Octopod does not know, or bypass in
    /// a session that was not launched in bypass. A reply that names none has the launched one.
    static func mode(_ reported: String?, launched: PermissionMode) -> PermissionMode? {
        guard let reported else { return launched }
        let known = PermissionMode.allCases.first { ClaudeLaunch.modeValue($0) == reported }
        return known == .bypass && launched != .bypass ? nil : known
    }

    private func announce(_ shaken: Handshake) {
        let reply = shaken.reply
        mapper.subscription = reply.subscription
        var events: [AgentEvent] = []
        if let conversation = launchedConversation {
            let model = spec.model.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
            mapper.readyAnnounced(model: model)
            events.append(.ready(AgentReady(
                conversationId: conversation, model: model, mode: shaken.mode, cliVersion: shaken.version.description,
                subscription: reply.subscription.map { TextSanitizer.plain($0, maxLength: ClaudeEventMapper.maxSubscriptionLength) })))
        }
        events.append(.catalog(ClaudeSession.catalog(sessionId: spec.sessionId, reply: reply, launched: spec.mode)))
        emit(events)
    }

    /// The conversation the first `system/init` must name. `nil` for a fork: its id is new.
    private var launchedConversation: String? {
        switch spec.conversation {
        case .new(let id), .resume(let id): id
        case .fork: nil
        }
    }

    // MARK: Lines

    /// Reads the transport to its end. Before each line it waits for room in the event queue.
    private func run(_ lines: AsyncStream<TransportEvent>) async {
        for await event in lines {
            await queue.room()
            switch event {
            case .line(let data): await received(data)
            case .oversizedLine(let bytes):
                count("oversized")
                emit([.notice(.oversizedLine(max(0, bytes)))])
            case .exited(let exit): ended(exit)
            }
        }
        // A stream that ends without `exited`: the process is gone all the same.
        ended(Self.lostExit)
    }

    private func received(_ data: Data) async {
        guard let inbound = ClaudeInbound.decode(data) else { return count("undecodable") }
        // A session stopped for cause shows nothing more of its process.
        guard failure == nil else { return }
        let now = clock()
        switch inbound {
        case .controlResponse(let id, let result): answered(id, result)
        case .controlRequest(let id, let request): await asked(id, request, at: now)
        case .controlCancel(let id):
            open[id] = nil
            emit(mapper.map(inbound, at: now))
        case .systemInit(let initial):
            guard admit(initial) else { return }
            awaitingTurn = false
            emit(mapper.map(inbound, at: now))
        case .result:
            awaitingTurn = false
            emit(mapper.map(inbound, at: now))
        case .unknown(let type): unread(type)
        default: emit(mapper.map(inbound, at: now))
        }
    }

    /// The answer to one of Octopod's requests. A refusal carries the CLI's code only.
    private func answered(_ id: String, _ result: Result<JSONValue, ClaudeControlError>) {
        let reply: ControlCorrelator.Reply = switch result {
        case .success(let value): .success(value)
        case .failure(let error): .failure(.refused(error.code ?? "error"))
        }
        if !correlator.resolve(id, reply) { count("unexpected-response") }
    }

    /// A line Octopod does not read. A `control_request` among them is one the CLI waits on
    /// and that cannot be answered (no usable id): the user is told once per line.
    private func unread(_ type: String) {
        count("unknown:" + type)
        if type == "control_request" { emit([.notice(.warning(Self.unanswerableRequestWarning))]) }
    }

    /// What every `system/init` must say. A session that fails it is stopped at once.
    private func admit(_ initial: ClaudeInit) -> Bool {
        if initial.apiKeySource != ClaudeEventMapper.subscriptionKeySource {
            fail(.apiKeyInUse)
        } else if initial.permissionMode == Self.bypassModeValue, spec.mode != .bypass {
            fail(.refused("bypass not launched"))
        } else if !sawInit, let launched = launchedConversation, launched.lowercased() != initial.sessionId.lowercased() {
            fail(.handshakeFailed("conversation mismatch"))
        }
        sawInit = true
        return failure == nil
    }

    /// Stops the session for good: `reason` is what every waiting and later call throws.
    private func fail(_ reason: AgentFailure) {
        failure = reason
        note("stopped: \(Self.code(of: reason))")
        correlator.failAll(reason)
        Task { await self.halt(interruptFirst: false, grace: .zero) }
    }

    func emit(_ events: [AgentEvent]) {
        queue.append(events)
    }

    // MARK: Stop

    /// Interrupts a running turn and waits at most `stopWait` for it to end, then stops the
    /// process with `stopGrace`. Safe to call at any time and more than once.
    public func stop() async -> AgentExit {
        await halt(interruptFirst: true, grace: Self.stopGrace)
    }

    /// One shutdown, whoever asks: later callers get the same exit.
    @discardableResult
    private func halt(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        if let stopping { return await stopping.value }
        let task = Task { await self.shutDown(interruptFirst: interruptFirst, grace: grace) }
        stopping = task
        return await task.value
    }

    private func shutDown(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        if interruptFirst, phase == .running, mapper.turnIsRunning {
            let deadline = clock().addingTimeInterval(Self.seconds(Self.stopWait))
            _ = try? await control(.interrupt, timeout: Self.stopWait)
            while phase == .running, mapper.turnIsRunning, clock() < deadline {
                try? await Task.sleep(for: tick)
            }
        }
        queue.drain()
        let reported = await transport.stop(grace: grace)
        // The pump delivers `exited` when the transport's stream ends.
        await pump?.value
        return ended(reported)
    }

    /// The process is gone: every waiter fails, every open request is withdrawn, and `exited`
    /// is the last event. The first exit reported stands.
    @discardableResult
    private func ended(_ reported: AgentExit) -> AgentExit {
        if let exit { return exit }
        let cleaned = AgentExit(
            status: reported.status, signal: reported.signal, reason: reported.reason,
            stderrTail: TextSanitizer.multiline(reported.stderrTail, maxBytes: ClaudeEventMapper.maxStderrBytes))
        exit = cleaned
        phase = .ended
        open = [:]
        awaitingTurn = false
        correlator.failAll(failure ?? .notRunning)
        emit(mapper.processEnded(reported, at: clock()))
        queue.finish()
        let seen = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        note("exited: \(cleaned.reason.rawValue)" + (seen.isEmpty ? "" : " lines: " + seen))
        return cleaned
    }

    // MARK: State and the log

    /// Throws what a call on a session that is not running must throw.
    func requireRunning() throws(AgentFailure) {
        if let failure { throw failure }
        guard phase == .running else { throw .notRunning }
    }

    /// Counts a kind of line for the log. Kinds are the CLI's names, already checked to be
    /// short identifiers; past `maxCountedKinds` distinct ones the rest count as one.
    func count(_ kind: String) {
        let key = counts[kind] != nil || counts.count < Self.maxCountedKinds ? kind : Self.otherKinds
        counts[key, default: 0] += 1
    }

    func note(_ text: String) {
        log("claude session \(spec.sessionId): \(text)")
    }

    /// A failure as a word for the log: never the text it carries.
    static func code(of failure: AgentFailure) -> String {
        switch failure {
        case .notRunning: "not running"
        case .launchFailed: "launch failed"
        case .handshakeFailed(let step): step
        case .timedOut: "timed out"
        case .refused(let code): code
        case .unsupported: "unsupported"
        case .apiKeyInUse: "api key in use"
        case .versionUnsupported: "version unsupported"
        }
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// The ids of the messages this session sent, which the mapper asks about from its
/// `ourMessageIds` closure. The most recent `limit` are kept.
final class ClaudeSentMessages: @unchecked Sendable {
    static let limit = 1_024

    private let lock = NSLock()
    private var order: [UUID] = []
    private var ids: Set<UUID> = []

    func insert(_ id: UUID) {
        lock.withLock {
            guard ids.insert(id).inserted else { return }
            order.append(id)
            if order.count > Self.limit { ids.remove(order.removeFirst()) }
        }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { ids.contains(id) }
    }
}
