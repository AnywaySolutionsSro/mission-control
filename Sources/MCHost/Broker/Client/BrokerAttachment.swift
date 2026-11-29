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

    /// How a transport ends.
    enum Ending {
        /// The agent has exited: the stream ends with `exited`.
        case exited(AgentExit)
        /// The host let go. The agent runs on.
        case detached
        /// The broker was not reached, or was lost. What the agent does is not known.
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
    let isLocked: @Sendable (URL) -> Bool
    let degradation: AsyncStream<BrokerDegradation?>.Continuation
    let gaps: AsyncStream<ClosedRange<Int64>>.Continuation

    /// `start()` was called. `run` begins a moment later, and whoever asks in between waits.
    private nonisolated let started = Mutex(false)
    var phase = Phase.idle
    /// The connection of an attached transport. Requests go out on it.
    var link: BrokerLink?
    /// A connection whose hello is not answered yet. Nothing but the hello is sent on it.
    var greeting: BrokerLink?
    /// When the broker first said `busy` in the row of tries that is under way.
    var busySince: Duration?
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
    /// The highest pin and checkpoint asked for. A broker that may have missed them gets them again.
    var pinned: Int64 = 0
    var checkpointed: Int64 = 0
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
        journal: @escaping @Sendable (URL) -> TransportReplay?, isLocked: @escaping @Sendable (URL) -> Bool,
        degradation: AsyncStream<BrokerDegradation?>.Continuation, gaps: AsyncStream<ClosedRange<Int64>>.Continuation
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
        self.isLocked = isLocked
        self.degradation = degradation
        self.gaps = gaps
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
            switch await answered() {
            case .again(let failure): last = failure
            case let decided: return decided
            }
        }
        return .failed(last)
    }

    /// One try, repeated while the broker says `busy`: every `limits.busyInterval`, for at
    /// most `limits.busyTimeout`. A broker says `busy` until it has seen its last host leave.
    private func answered() async -> Attempt {
        var attempt = await attempt()
        while case .again(.busy) = attempt {
            let since = busySince ?? clock.now()
            busySince = since
            guard clock.now() - since < limits.busyTimeout else { return .failed(.busy) }
            try? await clock.sleep(limits.busyInterval)
            attempt = await self.attempt()
        }
        busySince = nil
        return attempt
    }

    /// One connection and one hello.
    private func attempt() async -> Attempt {
        guard phase != .ended else { return .failed(.unreachable) }
        let link: BrokerLink
        do {
            link = try await connect(socket)
        } catch {
            switch error {
            // Nobody listens. That is the broker's end only when nothing holds its folder.
            case .gone: return isLocked(folder) ? .again(.notListening) : .failed(.gone)
            case .rejected: return .failed(.invalid)
            case .failed: return .again(.unreachable)
            }
        }
        guard phase != .ended else {
            link.close()
            return .failed(.unreachable)
        }
        generation += 1
        // Until the welcome, this is not the transport's connection: a request made
        // meanwhile waits, and goes out after the ones before it (`resend`).
        greeting = link
        watch(for: limits.helloTimeout)
        // A replay is asked for whole; a reconnect names what it already has.
        let after = collector == nil && phase == .live && lastSeq > 0 ? lastSeq : nil
        link.send(.hello(protocols: Array(BrokerProtocol.supported), build: build, afterSeq: after))
        let first = await link.next()
        unwatch()
        greeting = nil
        guard phase != .ended else { return .failed(.unreachable) }
        return greeted(first, on: link)
    }

    /// Judges the first answer to a hello.
    private func greeted(_ first: BrokerToHost?, on link: BrokerLink) -> Attempt {
        switch first {
        case .welcome(let welcome)?:
            guard accepts(welcome) else { return refuse(link, .failed(.invalid)) }
            agent = welcome.agentRunning ? welcome.agent : nil
            self.link = link
            // A broker that is still degraded says so after its replay. One that is not says nothing.
            degradation.yield(nil)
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
        // The pin goes first: a checkpoint must never reach a broker that lost the pin.
        if pinned > 0 { link.send(.pin(seq: pinned)) }
        if checkpointed > 0 { link.send(.checkpoint(seq: checkpointed)) }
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
        link.close()
        self.link = nil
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
        greeting?.close()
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
            finishReplay(exit: exit)
            end(.exited(exit))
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
        guard gap.upperBound > lastSeq else { return }
        // Only the part that is news: what was already seen is not missing.
        gaps.yield(max(gap.lowerBound, lastSeq + 1)...gap.upperBound)
        lastSeq = gap.upperBound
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
        finishReplay(exit: nil)
        becomeLive()
    }

    /// The replay is what was collected, and its gaps are told like live ones.
    private func finishReplay(exit: AgentExit?) {
        guard let collector else { return }
        replayed = collector.replay(exit: exit)
        collector.gaps.forEach { gaps.yield($0) }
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

    func resumeAttachWaiters() {
        decided = true
        let waiters = attachWaiters
        attachWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Returns once the launch or the attach is decided, either way.
    func attached() async {
        guard !decided, phase == .attaching || phase == .idle && started.withLock({ $0 }) else { return }
        await withCheckedContinuation { attachWaiters.append($0) }
    }

    // MARK: - The end

    /// The broker cannot be reached. Only when nobody listens and nothing holds its folder
    /// is that the session's end: the journal on disk then says how it went on. Its lines
    /// are delivered, and its exit, or a crash when it has none. Any other failure ends the
    /// stream without an exit, because the agent may well run.
    private func vanished(_ failure: BrokerFailure) async {
        guard failure == .gone else { return lose(failure) }
        self.failure = failure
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
        if disk != nil { finishReplay(exit: disk?.exit) }
        end(.exited(disk?.exit ?? Self.crashed))
    }

    /// A journal as the broker would have sent it: records, gaps and drops by their numbers.
    static func messages(of replay: TransportReplay?) -> [BrokerToHost] {
        guard let replay else { return [] }
        let items: [(seq: Int64, message: BrokerToHost)] =
            replay.records.map { ($0.seq, .record($0)) } + replay.gaps.map { ($0.lowerBound, .gap(from: $0.lowerBound, to: $0.upperBound)) }
            + replay.drops.map { ($0.seq, .dropped($0)) }
        return items.sorted { $0.seq < $1.seq }.map(\.message)
    }

    /// The broker was not reached or was lost, or what it sent cannot be trusted.
    func lose(_ failure: BrokerFailure) {
        end(.failed(failure))
    }

    /// Ends the transport, once. Only an agent's exit puts `exited` on the stream.
    func end(_ ending: Ending) {
        guard phase != .ended else { return }
        phase = .ended
        if case .failed(let failure) = ending { self.failure = failure }
        if case .exited(let exit) = ending { self.exit = exit }
        agent = nil
        collector = nil
        unwatch()
        greeting?.close()
        greeting = nil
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
        gaps.finish()
    }

    func detach() {
        end(.detached)
    }

    // MARK: - The stream

    /// Queues one event for the reader, waiting for room first. One event always fits an
    /// empty queue.
    private func deliver(_ event: TransportEvent, seq: Int64) async {
        while !abandoned, phase != .ended, isFull(adding: event) {
            await withCheckedContinuation { roomWaiter = $0 }
        }
        guard phase != .ended else { return }
        enqueue(event, seq: seq)
    }

    /// While a write waits for its answer or a stop for the exit, what they wait for sits
    /// behind the agent's lines on the connection. The bound is then the hard one, so the
    /// connection is read on past lines nobody has taken yet.
    private func isFull(adding event: TransportEvent) -> Bool {
        let waiting = queue.count - head
        let relaxed = !pending.isEmpty || stopGraceMs != nil
        let lines = relaxed ? limits.hardQueuedLines : limits.maxQueuedLines
        let bytes = relaxed ? limits.hardQueuedBytes : limits.maxQueuedBytes
        return waiting > 0 && (waiting >= lines || queuedBytes + Self.size(of: event) > bytes)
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

    func makeRoom() {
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
}
