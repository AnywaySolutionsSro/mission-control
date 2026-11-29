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
///   that call and never ends the session. The clock must move.
/// - **Writes and `stop()`** are bounded in real time too (`writeTimeout`, `stopWait`): a
///   process that stopped reading its input cannot hold a call or the shutdown.
/// - **Bounded.** Events wait in an `AgentEventQueue`; while it is full no line is read.
/// - **Restore.** Over a transport that attached to a process that was already running,
///   `start()` sends no `initialize`: it folds the journal (`ClaudeSession+Restore.swift`).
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
    /// What `stop()` gives the process to exit after its input closed.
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
    /// The process no longer takes its input: the session was stopped.
    static let unresponsiveWarning = "unresponsive"
    /// Refusals that may wait to be written. They are written one after the other, so a
    /// burst from a process that reads its input drains at once; one more than this means
    /// the process has taken none for as long as it took to ask that often.
    static let maxQueuedRefusals = 256

    public nonisolated let events: AsyncStream<AgentEvent>

    let spec: AgentLaunchSpec
    let transport: any AgentTransport
    let clock: @Sendable () -> Date
    let requestTimeout: Duration
    /// The longest one line may take to be written, in real time.
    let writeTimeout: Duration
    /// How long `stop()` waits for an interrupted turn to end: on the injected clock and in
    /// real time, whichever is over first.
    let stopWait: Duration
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
    /// A write did not return in time: no later write is tried.
    var inputStuck = false
    /// Refusals waiting to be written, oldest first, and whether a task is writing them.
    var refusals: [ClaudeOutbound] = []
    var isRefusing = false
    /// The id of the `initialize` request: only its answer is the handshake's.
    var handshakeId: String?
    /// A journal is being folded: nothing is written, and its records are the past.
    var restoring = false
    /// The refusals a fold found no answer to so far, by request id; how many it met; and
    /// whether one could not be kept.
    var owed: [String: OwedRefusal] = [:]
    var owedCount = 0
    var owedOverflowed = false
    /// `cancel_async_message` requests of an earlier host that have no answer yet, by request
    /// id, with the message each names.
    var cancelling: [String: UUID] = [:]
    /// The requests that were answered, by this session or in the journal it was restored from.
    var closed = RecentIds(limit: ClaudeSession.maxClosedRequests)
    /// `history-incomplete` was raised: it is raised once.
    private var toldIncomplete = false
    /// A `system/init` was read, or may be among the lines a journal no longer holds.
    var sawInit = false
    /// Why the `initialize` reply was not accepted.
    var handshakeRefusal: AgentFailure?
    private var exit: AgentExit?
    private var pump: Task<Void, Never>?
    private var stopping: Task<AgentExit, Never>?
    /// The one shutdown has begun.
    var isStopping: Bool { stopping != nil }
    private var counts: [String: Int] = [:]

    /// `clock` is what request deadlines are measured on: it must move (a real clock, or one
    /// that does not count system sleep). `log` gets ids, counts and codes.
    public init(
        spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
        requestTimeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10), stopWait: Duration = .seconds(5),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.spec = spec
        self.transport = transport
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.writeTimeout = writeTimeout
        self.stopWait = stopWait
        self.log = log
        tick = min(max(requestTimeout / 8, Self.minTick), Self.maxTick)
        let queue = AgentEventQueue(limit: Self.maxQueuedEvents)
        let sent = ClaudeSentMessages()
        self.queue = queue
        self.sent = sent
        mapper = ClaudeEventMapper(sessionId: spec.sessionId) { sent.contains($0) }
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: { queue.abandon() })
        // A consumer that cancels takes the process with it, through the one shutdown.
        queue.whenAbandoned { [weak self] in
            Task { await self?.halt(interruptFirst: false, grace: Self.stopGrace) }
        }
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
    /// whose conversation id only its first `system/init` names) and `catalog`. A transport
    /// that attached to a process that was already running is asked for its replay first:
    /// the session is then restored from it, no `initialize` is sent, and the live stream is
    /// read only after the last record. On any failure the process is stopped before this
    /// throws.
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
        do {
            if let replay = try await journaled() {
                try fold(replay)
                // A process the journal says has exited is asked and read no more.
                if phase == .running {
                    settle()
                    pump = Task { await self.run(lines) }
                }
            } else {
                pump = Task { await self.run(lines) }
                try await handshake()
            }
        } catch {
            await refuseStart(error)
            throw error
        }
    }

    /// A start that failed: the process is stopped before the failure is thrown.
    func refuseStart(_ error: AgentFailure) async {
        if error == .apiKeyInUse { failure = error }
        note("handshake failed: \(Self.code(of: error))")
        await halt(interruptFirst: false, grace: .zero)
    }

    /// An `initialize` reply that passed every check.
    private struct Handshake {
        let reply: ClaudeInitializeReply
        let version: AgentVersion
        let mode: PermissionMode
    }

    /// Sends `initialize` and waits for the reading task to have judged the reply.
    private func handshake() async throws(AgentFailure) {
        let id = correlator.next()
        handshakeId = id
        do {
            _ = try await control(.initialize, id: id)
        } catch {
            throw failure ?? .handshakeFailed(Self.code(of: error))
        }
        if let handshakeRefusal { throw handshakeRefusal }
    }

    /// The `initialize` reply, judged where it is read: `ready` and `catalog` go out before
    /// anything the process writes after it. A reply that fails a check is kept for `start()`.
    private func shake(_ raw: JSONValue) {
        do throws(AgentFailure) {
            let shaken = try Self.checked(raw, launched: spec.mode)
            phase = .running
            announce(shaken)
        } catch {
            handshakeRefusal = error
        }
    }

    /// What the reply must say, in this order: it is readable, the version is supported, the
    /// account is a subscription, the mode is one the launch could have produced.
    private static func checked(_ raw: JSONValue, launched: PermissionMode) throws(AgentFailure) -> Handshake {
        guard let reply = ClaudeInitializeReply(raw) else { throw .handshakeFailed("unreadable reply") }
        guard let version = reply.version.flatMap(AgentVersion.parse) else {
            throw .versionUnsupported(found: unknownVersion, supported: supportedVersions)
        }
        guard version >= ClaudeLaunch.minimumVersion else {
            throw .versionUnsupported(found: version.description, supported: supportedVersions)
        }
        guard reply.apiProvider == firstPartyProvider, reply.subscription != nil else { throw .apiKeyInUse }
        guard let mode = mode(reply.permissionMode, launched: launched) else {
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
            case .line(let data): received(data)
            case .oversizedLine(let bytes): dropped(bytes: bytes)
            case .exited(let exit): ended(exit)
            }
        }
        // A stream that ends without `exited`: the process is gone all the same.
        ended(Self.lostExit)
    }

    /// One line of the process. `time` is when a journal took it; a live line has the clock's.
    func received(_ data: Data, at time: Date? = nil) {
        guard let inbound = ClaudeInbound.decode(data) else { return count("undecodable") }
        // A session stopped for cause shows nothing more of its process.
        guard failure == nil else { return }
        let now = time ?? clock()
        switch inbound {
        case .controlResponse(let id, let result): answered(id, result)
        case .controlRequest(let id, let request): asked(id, request, at: now)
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

    /// A line of the process that was too long to keep, live or in a journal. It is shown
    /// where it was, and the first one also says that the history is incomplete.
    func dropped(bytes: Int) {
        count("oversized")
        emit([.notice(.oversizedLine(max(0, bytes)))] + incomplete())
    }

    /// `history-incomplete`, the first time: lines of the process are gone for good.
    private func incomplete() -> [AgentEvent] {
        guard !toldIncomplete else { return [] }
        toldIncomplete = true
        return [.notice(.warning(Self.incompleteHistoryWarning))]
    }

    /// The answer to one of Octopod's requests. A refusal carries the CLI's code only.
    private func answered(_ id: String, _ result: Result<JSONValue, ClaudeControlError>) {
        // Only the answer to `initialize` itself, and only while no shutdown is under way.
        if phase == .starting, id == handshakeId, stopping == nil, case .success(let raw) = result { shake(raw) }
        // A cancel an earlier host asked for and did not live to hear the answer to.
        if let message = cancelling.removeValue(forKey: id), case .success(let value) = result, value["cancelled"] == .bool(true) {
            mapper.dequeued(message)
            emit([.inputState(clientId: message, .dropped)])
        }
        let reply: ControlCorrelator.Reply = switch result {
        case .success(let value): .success(value)
        case .failure(let error): .failure(.refused(error.code ?? "error"))
        }
        // In a journal every answer is one an earlier host waited for: none is unexpected.
        if !correlator.resolve(id, reply), !restoring { count("unexpected-response") }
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

    /// The process no longer reads its input (a write did not return in `writeTimeout`, or
    /// more refusals wait than `maxQueuedRefusals`):
    /// the user is told, and the session is stopped for good. Every later call throws
    /// `timedOut("write")`.
    func unresponsive() {
        guard failure == nil else { return }
        inputStuck = true
        emit([.notice(.warning(Self.unresponsiveWarning))])
        fail(.timedOut(Self.writeStep))
    }

    /// Stops the session for good: `reason` is what every waiting and later call throws.
    private func fail(_ reason: AgentFailure) {
        failure = reason
        note("stopped: \(Self.code(of: reason))")
        correlator.failAll(reason)
        // A fold stops nothing itself: whoever folds ends the session when the fold throws.
        if !restoring { Task { await self.halt(interruptFirst: false, grace: .zero) } }
    }

    func emit(_ events: [AgentEvent]) {
        queue.append(events)
    }

    // MARK: Stop

    /// Interrupts a running turn and waits at most `stopWait` for it to end, then stops the
    /// process with `stopGrace`. Safe to call at any time and more than once. Nothing in it
    /// waits on the process without a bound in real time.
    public func stop() async -> AgentExit {
        await halt(interruptFirst: true, grace: Self.stopGrace)
    }

    /// One shutdown, whoever asks: later callers get the same exit.
    @discardableResult
    func halt(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        if let stopping { return await stopping.value }
        let task = Task { await self.shutDown(interruptFirst: interruptFirst, grace: grace) }
        stopping = task
        return await task.value
    }

    private func shutDown(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        // From here on a consumer that is behind no longer holds the reading back, so the
        // interrupted turn's `result` is read even when nobody takes events.
        queue.drain()
        if interruptFirst, phase == .running, mapper.turnIsRunning {
            // The interrupt goes out in its own task: its write and its answer are not waited for.
            Task { _ = try? await self.control(.interrupt, timeout: self.stopWait) }
            let deadline = clock().addingTimeInterval(Self.seconds(stopWait))
            let realDeadline = ContinuousClock.now + stopWait
            while phase == .running, mapper.turnIsRunning, clock() < deadline, ContinuousClock.now < realDeadline {
                try? await Task.sleep(for: tick)
            }
        }
        let reported = await transport.stop(grace: grace)
        // The pump delivers `exited` when the transport's stream ends.
        await pump?.value
        return ended(reported)
    }

    /// The process is gone: every waiter fails, every open request is withdrawn, and `exited`
    /// is the last event. The first exit reported stands.
    @discardableResult
    func ended(_ reported: AgentExit) -> AgentExit {
        if let exit { return exit }
        let cleaned = AgentExit(
            status: reported.status, signal: reported.signal, reason: reported.reason,
            stderrTail: TextSanitizer.multiline(reported.stderrTail, maxBytes: ClaudeEventMapper.maxStderrBytes),
            lost: reported.lost)
        exit = cleaned
        phase = .ended
        open = [:]
        awaitingTurn = false
        correlator.failAll(failure ?? .notRunning)
        emit((cleaned.lost > 0 ? incomplete() : []) + mapper.processEnded(reported, at: clock()))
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

    /// False when the id was there already.
    @discardableResult
    func insert(_ id: UUID) -> Bool {
        lock.withLock {
            guard ids.insert(id).inserted else { return false }
            order.append(id)
            if order.count > Self.limit { ids.remove(order.removeFirst()) }
            return true
        }
    }

    func remove(_ id: UUID) {
        lock.withLock {
            guard ids.remove(id) != nil else { return }
            order.removeAll { $0 == id }
        }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { ids.contains(id) }
    }
}
