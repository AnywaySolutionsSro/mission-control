import Darwin
import Dispatch
import Foundation
import Synchronization

enum BrokerSocketError: Error, Equatable, Sendable {
    /// The path is not absolute, holds a NUL or does not fit `sun_path`.
    case invalidPath
    /// Something that is not a socket of this user is at the path. It is left alone.
    case occupied
    /// Another broker listens on the path. Its socket is left alone.
    case alreadyRunning
    /// The process on the other end does not run as this user.
    case peerRejected
    /// A system call failed with `code` (an `errno` value).
    case system(call: String, code: Int32)
}

/// The system calls under a broker's socket.
enum BrokerSocket {
    /// Returns `result` when it is not negative, and throws with `errno` otherwise.
    @discardableResult
    static func check(_ result: Int32, _ call: String) throws(BrokerSocketError) -> Int32 {
        guard result >= 0 else { throw .system(call: call, code: errno) }
        return result
    }

    /// A new Unix stream socket, close-on-exec: a broker's listener, a link's connection and
    /// every probe of a broker's socket. macOS has no `SOCK_CLOEXEC`, so the flag follows at
    /// once; every child is started with `POSIX_SPAWN_CLOEXEC_DEFAULT` or Foundation's
    /// `Process`, which pass it on in neither case, even in that moment.
    static func stream() throws(BrokerSocketError) -> Int32 {
        let descriptor = try check(socket(AF_UNIX, SOCK_STREAM, 0), "socket")
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    /// Calls `body` with `path` as a `sockaddr_un`.
    static func withAddress<R>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) throws(BrokerSocketError) -> R {
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= BrokerPaths.maxSocketPath else { throw .invalidPath }
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// The effective uid of the process on the other end, or nil when the socket cannot say.
    @Sendable static func uid(of descriptor: Int32) -> uid_t? {
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(descriptor, &uid, &gid) == 0 else { return nil }
        return uid
    }

    /// The process that connected (`LOCAL_PEERPID`), or nil when the socket cannot say.
    static func pid(of descriptor: Int32) -> Int32? {
        var pid = pid_t()
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }
}

/// One connected socket between a host and a broker, carrying `BrokerLine`s.
///
/// The control socket's `LineConnection` stops at 1 MiB a line. A broker's line carries an
/// agent line of up to 8 MiB, so this connection has its own bound.
///
/// - **Reading** is one line at a time, and at most one line's limit is held. A line over
///   the limit ends the connection.
/// - **Writing** never blocks the caller: `send` queues the bytes behind those queued before.
///   `isCongested` says when more than `highWater` bytes wait. Two things close the
///   connection: more than `maxPending` bytes queued, and one message that is not written
///   in full within `sendTimeout` of its turn. Both are deadlines, not idle times: a reader
///   that takes a byte now and then does not keep the connection. What the other end missed
///   is in the journal.
final class BrokerChannel: Sendable {
    struct Limits: Sendable {
        /// The longest line, in either direction.
        var maxLineBytes = BrokerLine.maxBytes(lineBytes: JournalLimits().maxLineBytes)
        /// Above this many queued bytes the sender should wait (`drained`).
        var highWater = 4 << 20
        /// The most bytes that may be queued. A `send` that would pass it closes the connection.
        var maxPending = 64 << 20
        /// How long one message may take to be written, from the moment its turn comes.
        var sendTimeout: Duration = .seconds(10)
        var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        /// Runs the block after the given time.
        var schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = BrokerChannel.schedule
    }

    private struct Output {
        var isShut = false
        var pending = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
        /// When the write that is under way began.
        var writingSince: ContinuousClock.Instant?
        /// A check of `writingSince` is scheduled.
        var watching = false
        /// The first line has not arrived yet (`expectFirstLine`).
        var awaitsFirstLine = false
    }

    private struct Input {
        var reader: BoundedLineReader
        var ready: [Data] = []
        var ended = false
    }

    private enum Next {
        case line(Data), end, more
    }

    private static let chunkBytes = 64 << 10

    private let descriptor: Int32
    private let limits: Limits
    private let output = Mutex(Output())
    private let input: Mutex<Input>
    private let readQueue = DispatchQueue(label: "octopod.broker.read")
    private let writeQueue = DispatchQueue(label: "octopod.broker.write")

    /// Takes over `descriptor`, a connected stream socket, and closes it when the last
    /// reference goes: never under a read or a write that still uses it.
    init(descriptor: Int32, limits: Limits) {
        self.descriptor = descriptor
        self.limits = limits
        input = Mutex(Input(reader: BoundedLineReader(maxLineBytes: limits.maxLineBytes)))
        var one: Int32 = 1
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // An accepted socket inherits the listener's non-blocking mode.
        _ = fcntl(descriptor, F_SETFL, 0)
    }

    /// Where deadlines are checked. A queue of its own gets a thread even when Dispatch's
    /// shared pool (`DispatchQueue.global()`) is full, so a deadline is not held back until
    /// what it guards against (a slow hello, a stuck write) has already happened. Its work is
    /// short: a look at the state and at most a `shutdown`.
    private static let timerQueue = DispatchQueue(label: "octopod.broker.timer")

    static let schedule: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = { delay, work in
        let (seconds, attoseconds) = delay.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        timerQueue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds), execute: work)
    }

    deinit {
        Darwin.close(descriptor)
    }

    /// Connects to the broker that listens at `path`. Throws unless it runs as this user.
    static func connect(
        path: String, limits: Limits = .init(), peerUid: (Int32) -> uid_t? = BrokerSocket.uid(of:)
    ) throws(BrokerSocketError) -> BrokerChannel {
        let channel = BrokerChannel(descriptor: try BrokerSocket.stream(), limits: limits)
        try BrokerSocket.check(try BrokerSocket.withAddress(path) { Darwin.connect(channel.descriptor, $0, $1) }, "connect")
        guard peerUid(channel.descriptor) == getuid() else { throw .peerRejected }
        return channel
    }

    var peerPid: Int32? { BrokerSocket.pid(of: descriptor) }

    /// Closes the connection unless `firstLineArrived()` is called within `timeout`: a
    /// deadline for the whole line, however slowly its bytes come.
    func expectFirstLine(within timeout: Duration) {
        output.withLock { $0.awaitsFirstLine = true }
        limits.schedule(timeout) { [weak self] in self?.closeIfFirstLineIsMissing() }
    }

    func firstLineArrived() {
        output.withLock { $0.awaitsFirstLine = false }
    }

    private func closeIfFirstLineIsMissing() {
        if output.withLock({ $0.awaitsFirstLine }) { close() }
    }

    // MARK: Reading

    /// The next line without its newline. Nil at the end of the stream, after a failure or a
    /// deadline, after `close()`, and for a line over the limit. One reader at a time.
    func readLine() async -> Data? {
        await withCheckedContinuation { continuation in
            readQueue.async { [self] in continuation.resume(returning: nextLine()) }
        }
    }

    /// On `readQueue`: reads until a line is complete or the stream ends.
    private func nextLine() -> Data? {
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        var next = input.withLock { Self.take(&$0) }
        while case .more = next {
            let count = chunk.withUnsafeMutableBytes { buffer in
                Spawn.retrying { Darwin.read(descriptor, buffer.baseAddress, buffer.count) }
            }
            chunk.withUnsafeBytes { buffer in
                input.withLock { Self.feed(&$0, UnsafeRawBufferPointer(rebasing: buffer[..<max(count, 0)])) }
            }
            next = input.withLock { Self.take(&$0) }
        }
        guard case .line(let line) = next else { return nil }
        return line
    }

    private static func take(_ input: inout Input) -> Next {
        if !input.ready.isEmpty { return .line(input.ready.removeFirst()) }
        return input.ended ? .end : .more
    }

    /// Nothing read is the end of the stream. A line over the limit ends it too: the lines
    /// before it are still handed out, nothing after it is.
    private static func feed(_ input: inout Input, _ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else {
            input.ended = true
            return
        }
        var lines: [Data] = []
        var oversized = false
        input.reader.feed(bytes) { event in
            if case .line(let line) = event, !oversized {
                lines.append(line)
            } else {
                oversized = true
            }
        }
        input.ready += lines
        input.ended = oversized
    }

    // MARK: Writing

    /// Queues `data` behind what was sent before. It never waits. After `close()`, and once
    /// a write has failed, the data is dropped. Data that would take the queue past
    /// `maxPending` closes the connection instead.
    func send(_ data: Data) {
        let queued = output.withLock { output in
            guard !output.isShut, output.pending + data.count <= limits.maxPending else { return false }
            output.pending += data.count
            return true
        }
        guard queued else { return close() }
        writeQueue.async { [self] in
            let failed = beginWrite() && SystemJournalFiles.writeAll(data) { Darwin.write(descriptor, $0.baseAddress, $0.count) } != 0
            if failed { close() }
            let waiters = output.withLock { output -> [CheckedContinuation<Void, Never>] in
                output.writingSince = nil
                output.pending -= data.count
                guard output.pending <= limits.highWater else { return [] }
                defer { output.waiters = [] }
                return output.waiters
            }
            waiters.forEach { $0.resume() }
        }
    }

    /// Notes when a write begins, and makes sure one check of it is scheduled. False when
    /// the connection is closed: nothing is written then.
    private func beginWrite() -> Bool {
        let (open, arm) = output.withLock { output -> (Bool, Bool) in
            guard !output.isShut else { return (false, false) }
            output.writingSince = limits.now()
            defer { output.watching = true }
            return (true, !output.watching)
        }
        if arm { limits.schedule(limits.sendTimeout) { [weak self] in self?.checkWrite() } }
        return open
    }

    /// Closes the connection when the write under way has had its time. A write that began
    /// later is checked again when its own time is up; with no write under way, nothing is
    /// scheduled until the next one.
    private func checkWrite() {
        let left: Duration? = output.withLock { output in
            guard let since = output.writingSince, !output.isShut else {
                output.watching = false
                return nil
            }
            return limits.sendTimeout - (limits.now() - since)
        }
        guard let left else { return }
        guard left > .zero else { return close() }
        limits.schedule(left) { [weak self] in self?.checkWrite() }
    }

    /// More is queued than the other end takes.
    var isCongested: Bool { output.withLock { !$0.isShut && $0.pending > limits.highWater } }

    /// Returns once the queue is at or below `highWater`, or the connection is closed.
    func drained() async {
        await withCheckedContinuation { continuation in
            let waits = output.withLock { output in
                guard !output.isShut, output.pending > limits.highWater else { return false }
                output.waiters.append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
    }

    /// Shuts the socket down in both directions, once. A pending read or write ends.
    func close() {
        let (first, waiters) = output.withLock { output in
            defer {
                output.isShut = true
                output.waiters = []
            }
            return (!output.isShut, output.waiters)
        }
        if first { shutdown(descriptor, SHUT_RDWR) }
        waiters.forEach { $0.resume() }
    }

    /// Closes after everything queued so far was written, or could not be.
    func finish() async {
        await withCheckedContinuation { continuation in
            writeQueue.async { [self] in
                close()
                continuation.resume()
            }
        }
    }
}

/// A broker's socket: `<data>/agents/<12 hex>.sock`, mode 0600 in a 0700 folder.
///
/// Only a process of this user is served; any other is closed before a byte is read. Each
/// connection must say `hello` first. One that is attached is then read line by line, and a
/// line that is too long or does not decode closes that connection and nothing else.
final class BrokerServer: Sendable {
    struct Options: Sendable {
        var channel = BrokerChannel.Limits()
        /// Connections served at once. One is the host; the others are being told `busy`.
        var maxConnections = 4
        /// How long a new connection has to say `hello`.
        var helloTimeout: Duration = .seconds(10)
        var peerUid: @Sendable (Int32) -> uid_t? = BrokerSocket.uid(of:)
        /// Accepts on a listening descriptor: the new descriptor (or -1) and `errno`.
        var accept: @Sendable (Int32) -> (descriptor: Int32, code: Int32) = BrokerServer.systemAccept
        /// How long accepting pauses after a failure such as `EMFILE`, instead of spinning.
        var acceptBackoff: Duration = .milliseconds(100)
    }

    private enum Phase {
        case idle
        case running(any DispatchSourceRead, device: dev_t, inode: ino_t)
        case stopped
    }

    private struct State {
        var phase = Phase.idle
        var channels: [UInt64: BrokerChannel] = [:]
        var lastId: UInt64 = 0
    }

    static let backlog: Int32 = 8

    private let path: String
    private let broker: AgentBroker
    private let options: Options
    private let queue = DispatchQueue(label: "octopod.broker.accept")
    private let state = Mutex(State())

    init(path: String, broker: AgentBroker, options: Options = .init()) {
        self.path = path
        self.broker = broker
        self.options = options
    }

    static let systemAccept: @Sendable (Int32) -> (descriptor: Int32, code: Int32) = { listener in
        let accepted = Darwin.accept(listener, nil, nil)
        return (accepted, errno)
    }

    /// Connections that are being served.
    var connectionCount: Int { state.withLock { $0.channels.count } }

    /// Binds the socket and starts to accept, once. The folder must already be private to
    /// this user. A socket that another broker listens on is left alone (`.alreadyRunning`).
    func start() throws(BrokerSocketError) {
        let claim = try Self.claim(path)
        try Self.removeStale(path)
        let listener = try Self.listen(path)
        withExtendedLifetime(claim) {}
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.descriptor, queue: queue)
        source.setEventHandler { [self] in acceptPending(listener.descriptor, source) }
        source.setCancelHandler { close(listener.descriptor) }
        state.withLock { $0.phase = .running(source, device: listener.device, inode: listener.inode) }
        source.resume()
    }

    /// Stops accepting, removes the socket file if it is still this server's, and closes
    /// every connection after what is queued for it was written.
    func stop() async {
        let open = state.withLock { state -> [BrokerChannel] in
            if case .running(let source, let device, let inode) = state.phase {
                source.cancel()
                Self.remove(path, device: device, inode: inode)
            }
            state.phase = .stopped
            defer { state.channels = [:] }
            return Array(state.channels.values)
        }
        for channel in open { await channel.finish() }
    }

    // MARK: Listening

    /// The lock on `.<socket name>.lock` beside the socket, held from the stale check until
    /// the socket listens.
    ///
    /// Two sessions whose ids share their first 12 hex digits share a socket path but not a
    /// folder, so their `broker.lock`s do not keep them apart. Without this lock, one broker
    /// could probe the other's socket between its `bind` and its `listen`, read "nobody
    /// listens" and remove it. A lock that another broker holds is `.alreadyRunning`; anything
    /// but a regular file of this user at the lock's path is `.occupied`. The file is a
    /// dot-file, which `BrokerScanner` and housekeeping pass over, and it stays: removing it
    /// would let a third broker lock a new file while the second still holds the old one.
    static func claim(_ path: String) throws(BrokerSocketError) -> HostLock {
        // A path that is no socket's is refused before anything is made next to it.
        _ = try BrokerSocket.withAddress(path) { _, _ in 0 }
        let lockPath = lockPath(for: path)
        let descriptor = try BrokerSocket.check(open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600), "open")
        close(descriptor)
        do {
            return try HostLock.acquire(at: URL(fileURLWithPath: lockPath))
        } catch {
            throw error == .alreadyRunning ? .alreadyRunning : .occupied
        }
    }

    /// `<folder>/.<socket name>.lock`.
    static func lockPath(for path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".lock").path
    }

    /// Removes a socket file that nobody listens on. Anything else at the path stays.
    static func removeStale(_ path: String) throws(BrokerSocketError) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw .occupied }
        let probe = try BrokerSocket.stream()
        defer { close(probe) }
        try checkProbe(try BrokerSocket.withAddress(path) { Darwin.connect(probe, $0, $1) == 0 ? 0 : errno })
        try BrokerSocket.check(unlink(path), "unlink")
    }

    /// What connecting to an existing socket file says. Something answered: a broker
    /// listens. Only "nobody listens" (`ECONNREFUSED`) and "already gone" (`ENOENT`) allow
    /// the file to be removed; with any other answer it stays.
    static func checkProbe(_ code: Int32) throws(BrokerSocketError) {
        guard code != 0 else { throw .alreadyRunning }
        guard code == ECONNREFUSED || code == ENOENT else { throw .system(call: "connect", code: code) }
    }

    /// A bound, listening, non-blocking socket at `path`, mode 0600, and its file's identity.
    static func listen(_ path: String) throws(BrokerSocketError) -> (descriptor: Int32, device: dev_t, inode: ino_t) {
        let descriptor = try BrokerSocket.stream()
        do {
            try BrokerSocket.check(try BrokerSocket.withAddress(path) { Darwin.bind(descriptor, $0, $1) }, "bind")
            try BrokerSocket.check(chmod(path, 0o600), "chmod")
            var info = stat()
            try BrokerSocket.check(lstat(path, &info), "lstat")
            try BrokerSocket.check(Darwin.listen(descriptor, backlog), "listen")
            try BrokerSocket.check(fcntl(descriptor, F_SETFL, O_NONBLOCK), "fcntl")
            return (descriptor, info.st_dev, info.st_ino)
        } catch {
            close(descriptor)
            throw error
        }
    }

    private static func remove(_ path: String, device: dev_t, inode: ino_t) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_dev == device, info.st_ino == inode else { return }
        unlink(path)
    }

    // MARK: Accepting (on `queue`)

    /// Accepts until the backlog is empty. A failure other than "nothing waits" pauses
    /// accepting for `acceptBackoff`.
    private func acceptPending(_ listener: Int32, _ source: any DispatchSourceRead) {
        var accepted = options.accept(listener)
        while accepted.descriptor >= 0 || accepted.code == EINTR {
            if accepted.descriptor >= 0 { admit(accepted.descriptor) }
            accepted = options.accept(listener)
        }
        if accepted.code != EAGAIN { backOff(source) }
    }

    private func backOff(_ source: any DispatchSourceRead) {
        source.suspend()
        let (seconds, attoseconds) = options.acceptBackoff.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { source.resume() }
    }

    /// Serves the connection when its peer runs as this user and there is room for it.
    private func admit(_ descriptor: Int32) {
        let channel = BrokerChannel(descriptor: descriptor, limits: options.channel)
        guard options.peerUid(descriptor) == getuid(), let id = register(channel) else {
            channel.close()
            return
        }
        Task { [self] in
            await serve(channel, id: id)
            state.withLock { _ = $0.channels.removeValue(forKey: id) }
        }
    }

    private func register(_ channel: BrokerChannel) -> UInt64? {
        state.withLock { state in
            guard state.channels.count < options.maxConnections else { return nil }
            state.lastId += 1
            state.channels[state.lastId] = channel
            return state.lastId
        }
    }

    // MARK: One connection

    private func serve(_ channel: BrokerChannel, id: UInt64) async {
        channel.expectFirstLine(within: options.helloTimeout)
        guard let first = await channel.readLine(), let hello = decode(first), case .hello = hello else {
            channel.close()
            return
        }
        channel.firstLineArrived()
        _ = await broker.ready()
        let peer = peer(channel, id: id)
        guard case .welcome = await broker.attach(peer, hello: hello) else {
            await channel.finish()
            return
        }
        while let line = await channel.readLine(), let message = decode(line) {
            _ = await broker.handle(message, from: peer)
        }
        await broker.detach(peer)
        channel.close()
    }

    private func decode(_ line: Data) -> HostToBroker? {
        try? BrokerLine.decode(HostToBroker.self, from: line, maxBytes: options.channel.maxLineBytes)
    }

    /// The connection as the broker uses it. A message that cannot be encoded within the
    /// line limit closes the connection: the host would otherwise miss it without knowing.
    private func peer(_ channel: BrokerChannel, id: UInt64) -> BrokerPeer {
        let maxLineBytes = options.channel.maxLineBytes
        return BrokerPeer(
            id: id, pid: channel.peerPid,
            send: { message in
                guard let line = try? BrokerLine.encode(message, maxBytes: maxLineBytes) else { return channel.close() }
                channel.send(line)
            },
            isCongested: { channel.isCongested },
            drained: { await channel.drained() },
            close: { channel.close() })
    }
}
