import Darwin
import Foundation
import Synchronization

/// The state behind one `BrokerTransport`: the connection, the replay, what waits for the
/// stream's reader, and the writes that wait for their answer.
///
/// One task (`run`) reads the connection. Everything else is a call into the actor.
actor BrokerAttachment {
    enum Phase {
        case idle, attaching, live, ended
    }

    /// A write that waits for `written` or `refused`.
    struct PendingWrite {
        let order: UInt64
        let line: Data
        let continuation: CheckedContinuation<TransportFailure?, Never>
        let timer: Task<Void, Never>
    }

    /// The replay of an attach, while it is being read.
    struct Collector {
        /// The last number the replay covers (`welcome.lastSeq`).
        var target: Int64
        /// The replay does not end at `target`: it ends with the agent's exit.
        var endsWithExit: Bool
        var records: [JournalRecord] = []
        var gaps: [ClosedRange<Int64>] = []
        var drops: [JournalDrop] = []
        var covered: Int64 = 0
        var bytes = 0

        var items: Int { records.count + gaps.count + drops.count }
        var isComplete: Bool { !endsWithExit && covered >= target }

        /// Whether `seq` is new: a number at or below one already covered is never kept twice.
        private mutating func cover(_ seq: Int64) -> Bool {
            guard seq > covered else { return false }
            covered = seq
            return true
        }

        mutating func add(_ record: JournalRecord) {
            guard cover(record.seq) else { return }
            bytes += record.line.count
            records.append(record)
        }

        mutating func add(_ gap: ClosedRange<Int64>) {
            if cover(gap.upperBound) { gaps.append(gap) }
        }

        mutating func add(_ drop: JournalDrop) {
            if cover(drop.seq) { drops.append(drop) }
        }

        func replay(exit: AgentExit?) -> TransportReplay {
            TransportReplay(records: records, gaps: gaps, drops: drops, exit: exit)
        }
    }

    enum Attempt {
        case attached(BrokerLink)
        /// Worth another try: `busy`, or no answer.
        case again(BrokerFailure)
        case failed(BrokerFailure)
    }

    static let crashed = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")

    let mode: BrokerTransport.Mode
    let sessionId: String
    let socket: URL
    let folder: URL
    let launcher: BrokerLauncher
    let connect: BrokerConnect
    let build: String
    let clock: BrokerClock
    let limits: BrokerTransport.Limits
    let journal: @Sendable (URL) -> TransportReplay?
    let degradation: AsyncStream<BrokerDegradation?>.Continuation

    /// `start()` was called. `run` begins a moment later, and whoever asks in between waits.
    private nonisolated let started = Mutex(false)
    var phase = Phase.idle
    var link: BrokerLink?
    /// Counts connections, so a watchdog only ever closes the one it was set for.
    var generation = 0
    var watched: Int?
    /// How many times in a row a connection was tried without being of use.
    var tries = 0
    var watchdog: Task<Void, Never>?
    var agent: ProcessIdentity?
    var failure: BrokerFailure?
    var collector: Collector?
    var replayed: TransportReplay?
    var attachWaiters: [CheckedContinuation<Void, Never>] = []
    /// The launch or the attach is decided, although the phase may not say so yet.
    var decided = false
    /// The highest number received: what a reconnect names as `afterSeq`.
    var lastSeq: Int64 = 0
    /// The number of the last record the stream's reader took.
    var takenSeq: Int64 = 0

    // The stream
    var queue: [(event: TransportEvent, seq: Int64)?] = []
    var head = 0
    var queuedBytes = 0
    var reader: CheckedContinuation<TransportEvent?, Never>?
    var roomWaiter: CheckedContinuation<Void, Never>?
    var abandoned = false

    // Requests
    var pending: [UUID: PendingWrite] = [:]
    var pendingBytes = 0
    var writeCount: UInt64 = 0
    var inputClosed = false
    var stopGraceMs: Int?
    var stopWaiters: [CheckedContinuation<AgentExit, Never>] = []
    var exit: AgentExit?

    init(
        mode: BrokerTransport.Mode, sessionId: String, socket: URL, folder: URL, launcher: BrokerLauncher,
        connect: @escaping BrokerConnect, build: String, clock: BrokerClock, limits: BrokerTransport.Limits,
        journal: @escaping @Sendable (URL) -> TransportReplay?, degradation: AsyncStream<BrokerDegradation?>.Continuation
    ) {
        self.mode = mode
        self.sessionId = sessionId
        self.socket = socket
        self.folder = folder
        self.launcher = launcher
        self.connect = connect
        self.build = build
        self.clock = clock
        self.limits = limits
        self.journal = journal
        self.degradation = degradation
    }

    // MARK: - The connection

    /// Notes that the transport was started. False when it already was.
    nonisolated func begin() -> Bool {
        started.withLock { started in
            defer { started = true }
            return !started
        }
    }

    /// Launches or attaches, then reads the connection until the agent's exit, a detach or
    /// the loss of the broker.
    func run() async {
        guard phase == .idle else { return }
        phase = .attaching
        if case .launch(let arguments) = mode {
            do {
                try await launcher.launch(arguments, build: build)
            } catch {
                return lose(.launch(error))
            }
        }
        var attempt = await connected()
        while case .attached(let link) = attempt {
            await read(link)
            guard phase != .ended else { return }
            attempt = await connected()
        }
        guard phase != .ended, case .failed(let failure) = attempt else { return }
        await vanished(failure)
    }

    /// Connects and says hello: at once the first time, then after each wait of
    /// `limits.backoff`, and never again once those are used up. The count starts over only
    /// when a connection was of use (`read`), so a broker that welcomes and drops every
    /// time is given up like one that never answers.
    private func connected() async -> Attempt {
        var last = BrokerFailure.unreachable
        while tries <= limits.backoff.count {
            if tries > 0 { try? await clock.sleep(limits.backoff[tries - 1]) }
            tries += 1
            guard phase != .ended else { return .failed(last) }
            switch await attempt() {
            case .again(let failure): last = failure
            case let decided: return decided
            }
        }
        return .failed(last)
    }

    /// One connection and one hello.
    private func attempt() async -> Attempt {
        let link: BrokerLink
        do {
            link = try await connect(socket)
        } catch {
            switch error {
            case .gone: return .failed(.gone)
            case .rejected: return .failed(.invalid)
            case .failed: return .again(.unreachable)
            }
        }
        guard phase != .ended else {
            link.close()
            return .failed(.unreachable)
        }
        generation += 1
        self.link = link
        watch(for: limits.helloTimeout)
        // A replay is asked for whole; a reconnect names what it already has.
        let after = collector == nil && phase == .live && lastSeq > 0 ? lastSeq : nil
        link.send(.hello(protocols: Array(BrokerProtocol.supported), build: build, afterSeq: after))
        let first = await link.next()
        unwatch()
        guard phase != .ended else { return .failed(.unreachable) }
        return greeted(first, on: link)
    }

    /// Judges the first answer to a hello.
    private func greeted(_ first: BrokerToHost?, on link: BrokerLink) -> Attempt {
        switch first {
        case .welcome(let welcome)?:
            guard accepts(welcome) else { return refuse(link, .failed(.invalid)) }
            agent = welcome.agentRunning ? welcome.agent : nil
            if phase == .attaching, case .attach = mode {
                collector = Collector(target: welcome.lastSeq, endsWithExit: !welcome.agentRunning)
                watch(for: limits.replayTimeout)
                finishReplayIfComplete()
            } else {
                becomeLive()
            }
            resend(on: link)
            return .attached(link)
        case .busy?: return refuse(link, .again(.busy))
        case .unsupported(let protocols)?: return refuse(link, .failed(.unsupported(protocols: protocols)))
        case nil: return refuse(link, .again(.unreachable))
        default: return refuse(link, .failed(.invalid))
        }
    }

    private func refuse(_ link: BrokerLink, _ attempt: Attempt) -> Attempt {
        link.close()
        self.link = nil
        return attempt
    }

    /// A welcome is for this session, in a version this build speaks. After a reconnect it
    /// is also for the same journal and the same agent as before.
    private func accepts(_ welcome: BrokerWelcome) -> Bool {
        guard welcome.sessionId == sessionId, BrokerProtocol.supported.contains(welcome.protocol) else { return false }
        guard phase == .live else { return true }
        return welcome.lastSeq >= lastSeq && (agent == nil || welcome.agent == nil || welcome.agent == agent)
    }

    /// What the broker may not have got before the connection broke, in the order it was sent.
    private func resend(on link: BrokerLink) {
        for (id, write) in pending.sorted(by: { $0.value.order < $1.value.order }) { link.send(.write(id: id, line: write.line)) }
        if inputClosed { link.send(.closeInput) }
        if let stopGraceMs { link.send(.stop(graceMs: stopGraceMs)) }
    }

    /// Reads one connection to its end. A connection was of use when the transport is live
    /// and it brought a message or lasted `limits.stableAfter`.
    private func read(_ link: BrokerLink) async {
        let since = clock.now()
        var progressed = false
        while let message = await link.next() {
            await handle(message)
            guard phase != .ended else { return }
            progressed = true
        }
        if phase == .live, progressed || clock.now() - since >= limits.stableAfter { tries = 0 }
        unwatch()
        if self.link != nil {
            link.close()
            self.link = nil
        }
    }

    /// Closes the connection of this moment unless `unwatch()` comes first. A broker that
    /// accepts and then says nothing is not waited for.
    private func watch(for timeout: Duration) {
        watchdog?.cancel()
        let generation = generation
        watched = generation
        watchdog = Task { [clock] in
            guard (try? await clock.sleep(timeout)) != nil else { return }
            self.expire(generation)
        }
    }

    private func unwatch() {
        watchdog?.cancel()
        watchdog = nil
        watched = nil
    }

    /// The watchdog's time is up. One that was set for an earlier connection, or that
    /// `unwatch()` already called off, closes nothing.
    func expire(_ generation: Int) {
        guard watched == generation else { return }
        watched = nil
        link?.close()
    }

    // MARK: - Messages

    private func handle(_ message: BrokerToHost) async {
        switch message {
        case .record(let record): await take(record)
        // A range that runs backwards is no range. The wire refuses one; so does this.
        case .gap(let from, let to): if from <= to { note(from...to) }
        case .dropped(let drop): await take(drop)
        case .written(let id, _): resolve(id, nil)
        case .refused(let id, let reason): refused(id, reason)
        case .degraded(let reason): degradation.yield(reason)
        case .recovered: degradation.yield(nil)
        case .exited(let exit, _):
            if let collector { replayed = collector.replay(exit: exit) }
            end(exit)
        // A second answer to the hello means nothing, and a later build's message is not for this one.
        case .welcome, .busy, .unsupported, .pong, .unknown: break
        }
    }

    private func take(_ record: JournalRecord) async {
        if collect({ $0.add(record) }) { return }
        guard record.seq > lastSeq else { return }
        lastSeq = record.seq
        // The host's own lines come back in a replay after a reconnect. They are no output.
        guard record.direction == .agentToHost else { return }
        await deliver(.line(record.line), seq: record.seq)
    }

    private func note(_ gap: ClosedRange<Int64>) {
        if collect({ $0.add(gap) }) { return }
        lastSeq = max(lastSeq, gap.upperBound)
    }

    private func take(_ drop: JournalDrop) async {
        if collect({ $0.add(drop) }) { return }
        guard drop.seq > lastSeq else { return }
        lastSeq = drop.seq
        await deliver(.oversizedLine(bytes: drop.bytes), seq: drop.seq)
    }

    /// Adds to the replay while one is being read, and returns whether one is. The replay is
    /// taken out while it is added to, so an append never copies it. More than any journal
    /// holds cannot be a replay.
    private func collect(_ add: (inout Collector) -> Void) -> Bool {
        guard var collecting = collector else { return false }
        collector = nil
        add(&collecting)
        let fits = collecting.bytes <= limits.maxReplayBytes && collecting.items <= limits.maxReplayItems
        collector = collecting
        if fits {
            finishReplayIfComplete()
        } else {
            lose(.invalid)
        }
        return true
    }

    private func finishReplayIfComplete() {
        guard collector?.isComplete == true else { return }
        replayed = collector?.replay(exit: nil)
        becomeLive()
    }

    /// The attach is through: from here on every record is live.
    private func becomeLive() {
        if let covered = collector?.covered, let target = collector?.target {
            lastSeq = max(covered, target)
            takenSeq = lastSeq
            collector = nil
        }
        unwatch()
        guard phase == .attaching else { return }
        phase = .live
        tries = 0
        resumeAttachWaiters()
    }

    private func resumeAttachWaiters() {
        decided = true
        let waiters = attachWaiters
        attachWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Returns once the launch or the attach is decided, either way.
    private func attached() async {
        guard !decided, phase == .attaching || phase == .idle && started.withLock({ $0 }) else { return }
        await withCheckedContinuation { attachWaiters.append($0) }
    }

    // MARK: - The end

    /// The broker cannot be reached. When nobody listens, the journal on disk says how the
    /// session went on: its lines are delivered, and its exit, or a crash when it has none.
    private func vanished(_ failure: BrokerFailure) async {
        self.failure = failure
        guard failure == .gone else { return end(Self.crashed) }
        let (journal, folder) = (journal, folder)
        let disk = await Task.detached { journal(folder) }.value
        guard phase != .ended else { return }
        if phase == .attaching, case .attach = mode {
            // The journal is the replay now, all of it: it does not end at a welcome's number.
            if collector == nil { collector = Collector(target: 0, endsWithExit: true) }
            collector?.endsWithExit = true
        } else {
            // Nothing is attached to: whoever waits for that must not hold up the lines.
            resumeAttachWaiters()
        }
        for message in Self.messages(of: disk) {
            await handle(message)
            guard phase != .ended else { return }
        }
        if let collector, disk != nil { replayed = collector.replay(exit: disk?.exit) }
        end(disk?.exit ?? Self.crashed)
    }

    /// A journal as the broker would have sent it: records, gaps and drops by their numbers.
    static func messages(of replay: TransportReplay?) -> [BrokerToHost] {
        guard let replay else { return [] }
        let items: [(seq: Int64, message: BrokerToHost)] =
            replay.records.map { ($0.seq, .record($0)) } + replay.gaps.map { ($0.lowerBound, .gap(from: $0.lowerBound, to: $0.upperBound)) }
            + replay.drops.map { ($0.seq, .dropped($0)) }
        return items.sorted { $0.seq < $1.seq }.map(\.message)
    }

    /// The broker was never reached, or what it sent cannot be trusted.
    private func lose(_ failure: BrokerFailure) {
        self.failure = failure
        end(Self.crashed)
    }

    /// Ends the transport, once: with the agent's exit, or with nil for a detach.
    private func end(_ exit: AgentExit?) {
        guard phase != .ended else { return }
        phase = .ended
        self.exit = exit
        agent = nil
        collector = nil
        unwatch()
        link?.close()
        link = nil
        if let exit { enqueue(.exited(exit), seq: lastSeq) }
        reader?.resume(returning: nil)
        reader = nil
        for id in Array(pending.keys) { resolve(id, .notRunning) }
        let waiters = stopWaiters
        stopWaiters = []
        waiters.forEach { $0.resume(returning: exit ?? Self.crashed) }
        resumeAttachWaiters()
        makeRoom()
        degradation.finish()
    }

    func detach() {
        end(nil)
    }

    // MARK: - The stream

    /// Queues one event for the reader, waiting for room first. One event always fits an
    /// empty queue. During a stop nothing waits: the exit must be read.
    private func deliver(_ event: TransportEvent, seq: Int64) async {
        while !abandoned, phase != .ended, stopGraceMs == nil, isFull(adding: event) {
            await withCheckedContinuation { roomWaiter = $0 }
        }
        guard phase != .ended else { return }
        enqueue(event, seq: seq)
    }

    private func isFull(adding event: TransportEvent) -> Bool {
        let waiting = queue.count - head
        return waiting > 0 && (waiting >= limits.maxQueuedLines || queuedBytes + Self.size(of: event) > limits.maxQueuedBytes)
    }

    private func enqueue(_ event: TransportEvent, seq: Int64) {
        guard !abandoned else { return }
        if let reader {
            self.reader = nil
            takenSeq = max(takenSeq, seq)
            return reader.resume(returning: event)
        }
        queue.append((event, seq))
        queuedBytes += Self.size(of: event)
    }

    private func makeRoom() {
        roomWaiter?.resume()
        roomWaiter = nil
    }

    /// The next event for the stream's reader. Nil once the stream has ended.
    func next() async -> TransportEvent? {
        if head < queue.count, let item = queue[head] {
            queue[head] = nil
            head += 1
            queuedBytes -= Self.size(of: item.event)
            // Taken slots are cut off once they are half of the array: constant work per event.
            if head * 2 >= queue.count {
                queue.removeFirst(head)
                head = 0
            }
            takenSeq = max(takenSeq, item.seq)
            makeRoom()
            return item.event
        }
        guard phase != .ended, !abandoned, reader == nil else { return nil }
        return await withCheckedContinuation { reader = $0 }
    }

    /// Nobody reads the stream any more: what waits is dropped, and so is what still comes.
    /// The connection stays, so writes, a stop and the exit still work.
    func abandon() {
        abandoned = true
        queue = []
        head = 0
        queuedBytes = 0
        reader?.resume(returning: nil)
        reader = nil
        makeRoom()
    }

    private static func size(of event: TransportEvent) -> Int {
        guard case .line(let line) = event else { return 0 }
        return line.count
    }

    // MARK: - Requests

    func replay() async -> TransportReplay? {
        await attached()
        return replayed
    }

    func identity() async -> ProcessIdentity? {
        await attached()
        return agent
    }

    func currentFailure() async -> BrokerFailure? {
        await attached()
        return failure
    }

    func position() -> Int64 {
        takenSeq
    }

    /// Sends one line and waits for the broker's answer. Nil when the agent has taken it.
    func write(_ line: Data, id: UUID) async -> TransportFailure? {
        guard line.count <= limits.maxLineBytes else { return .lineTooLong(bytes: line.count) }
        // The agent would read a line with a newline as two messages.
        guard !line.contains(UInt8(ascii: "\n")) else { return .writeFailed(errno: EINVAL) }
        await attached()
        guard phase == .live else { return .notRunning }
        guard pending[id] == nil else { return .writeFailed(errno: EALREADY) }
        // One line always fits when nothing waits; beyond that both the count and the bytes are bounded.
        guard pending.isEmpty || pending.count < limits.maxPendingWrites && pendingBytes + line.count <= limits.maxPendingWriteBytes else {
            return .writeFailed(errno: EAGAIN)
        }
        pendingBytes += line.count
        writeCount += 1
        let timer = Task { [clock, limits] in
            guard (try? await clock.sleep(limits.writeTimeout)) != nil else { return }
            self.resolve(id, .writeFailed(errno: ETIMEDOUT))
        }
        return await withCheckedContinuation { continuation in
            pending[id] = PendingWrite(order: writeCount, line: line, continuation: continuation, timer: timer)
            // Without a connection it is sent after the reconnect.
            link?.send(.write(id: id, line: line))
        }
    }

    private func resolve(_ id: UUID, _ failure: TransportFailure?) {
        guard let write = pending.removeValue(forKey: id) else { return }
        pendingBytes -= write.line.count
        write.timer.cancel()
        write.continuation.resume(returning: failure)
    }

    private func refused(_ id: UUID, _ reason: String) {
        guard let write = pending[id] else { return }
        resolve(id, Self.failure(refusal: reason, bytes: write.line.count))
    }

    /// A broker's reason for refusing a write (`BrokerRefusal`), as the failure a driver
    /// knows. A reason this build does not know is an I/O failure: never a success.
    static func failure(refusal reason: String, bytes: Int) -> TransportFailure {
        switch reason {
        case BrokerRefusal.diskFull: .writeFailed(errno: ENOSPC)
        case BrokerRefusal.journalFull: .writeFailed(errno: EDQUOT)
        case BrokerRefusal.lineTooLarge: .lineTooLong(bytes: bytes)
        case BrokerRefusal.invalidLine: .writeFailed(errno: EINVAL)
        case BrokerRefusal.agentExited: .notRunning
        case BrokerRefusal.inputClosed, BrokerRefusal.notDelivered: .writeFailed(errno: EPIPE)
        case BrokerRefusal.agentNotReading: .writeFailed(errno: EAGAIN)
        default: .writeFailed(errno: EIO)
        }
    }

    func closeInput() async {
        await attached()
        guard phase == .live, !inputClosed else { return }
        inputClosed = true
        link?.send(.closeInput)
    }

    func checkpoint(through seq: Int64) {
        let through = min(seq, takenSeq)
        guard phase == .live, through > 0 else { return }
        link?.send(.checkpoint(seq: through))
    }

    func pinHandshake() {
        guard phase == .live, case .launch = mode, takenSeq > 0 else { return }
        link?.send(.pin(seq: takenSeq))
    }

    /// Asks the broker to stop the agent, and waits for the exit: at most `grace` and
    /// `limits.stopMargin`. After that the connection is given up.
    func stop(grace: Duration) async -> AgentExit {
        await attached()
        if let exit { return exit }
        guard phase == .live else { return Self.crashed }
        let graceMs = Self.milliseconds(grace)
        // A second stop counts with the broker only when its grace is shorter.
        if stopGraceMs.map({ graceMs < $0 }) ?? true {
            stopGraceMs = graceMs
            link?.send(.stop(graceMs: graceMs))
            makeRoom()
        }
        let timer = Task { [clock, limits] in
            guard (try? await clock.sleep(.milliseconds(graceMs) + limits.stopMargin)) != nil else { return }
            self.end(Self.crashed)
        }
        let exit = await withCheckedContinuation { stopWaiters.append($0) }
        timer.cancel()
        return exit
    }

    /// A grace as the wire carries it: whole milliseconds, 0 to `BrokerProtocol.maxGraceMs`.
    static func milliseconds(_ grace: Duration) -> Int {
        let (seconds, attoseconds) = grace.components
        let limit = Int64(BrokerProtocol.maxGraceMs)
        guard seconds < limit / 1_000 else { return Int(limit) }
        return Int(max(max(seconds, -1) * 1_000 + attoseconds / 1_000_000_000_000_000, 0))
    }
}
