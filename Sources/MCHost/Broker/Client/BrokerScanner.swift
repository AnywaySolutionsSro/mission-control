import Darwin
import Foundation

/// What the host found in one entry of `<data>/agents`.
public enum BrokerScan: Equatable, Sendable {
    /// A broker answers on the session's socket. Attach to it.
    case live(sessionId: String, meta: BrokerMeta)
    /// Nobody listens and no broker holds the folder. `replay` is the journal on disk (nil
    /// when the folder holds none), and `agentAlive` is the agent's process when it still
    /// runs: the same pid, group and start time that `meta.json` names.
    case dead(sessionId: String, meta: BrokerMeta?, replay: TransportReplay?, agentAlive: ProcessIdentity?)
    /// A broker answers and speaks none of this build's protocol versions. It is drained:
    /// stopped by the identity in `meta`, then read as a dead one.
    case incompatible(sessionId: String, meta: BrokerMeta)
    /// Something is there, or may be, and could not be talked to: a process holds the
    /// folder without listening, a connection got no usable answer in time, connecting
    /// failed for a reason that says nothing, or a broker answered before its `meta.json`
    /// was written. Nothing is stopped, reaped or deleted for it: the host shows it to the
    /// user, and a later scan may find it live or dead.
    case unreachable(sessionId: String, meta: BrokerMeta?)
    /// Not a session's folder, or one that cannot be trusted: its name, its mode, its
    /// `meta.json`, or a peer that is another user's or answers for another session.
    /// Nothing in it was read beyond `meta.json`. `folder` is a file name: untrusted text.
    case invalid(folder: String)
}

/// One scan: what was judged, and what was left out.
public struct BrokerScanReport: Equatable, Sendable {
    /// One result per judged entry, in the order of their names.
    public let entries: [BrokerScan]
    /// Entries beyond `BrokerScanner.maxFolders`. They were not looked at.
    public let skipped: Int
    /// The names of those entries, in order: untrusted text. Empty when the count alone is known.
    public let unjudged: [String]
    /// `agents` is there and is not a private directory of this user, or could not be
    /// listed: nothing in it was judged, and any session may have a broker in it.
    public let unreadable: Bool

    public init(entries: [BrokerScan], skipped: Int) {
        self.init(entries: entries, unjudged: [], unreadable: false, skipped: skipped)
    }

    public init(entries: [BrokerScan], unjudged: [String], unreadable: Bool = false) {
        self.init(entries: entries, unjudged: unjudged, unreadable: unreadable, skipped: unjudged.count)
    }

    private init(entries: [BrokerScan], unjudged: [String], unreadable: Bool, skipped: Int) {
        self.entries = entries
        self.unjudged = unjudged
        self.unreadable = unreadable
        self.skipped = skipped
    }
}

/// Sorts what is in `<data>/agents` at the host's start (spec §6a.2, start-up step 1).
///
/// - **Confined.** Only entries of the private `agents` folder are looked at. An entry must
///   be named like a session id and be a private directory of this user, not a link.
///   `meta.json` must name that same session. Nothing a file says is run.
/// - **Dead means certain.** A session is `dead` only when connecting fails with "nobody
///   listens" and no process holds the folder's lock. Whatever else goes wrong, the entry
///   is `live`, `incompatible`, `unreachable` or `invalid`, and nobody deletes or reaps on
///   a guess.
/// - **Bounded.** One probe waits at most `probeTimeout` on the injected clock, at most
///   `maxConcurrentProbes` run at a time, and at most `maxFolders` entries are judged.
/// - **Not during a launch.** A broker takes its folder's lock before it binds its socket
///   and writes `meta.json` after, so a session that is starting is `unreachable`, never
///   `dead`. Still, the host scans before it launches anything, and never while a launch
///   of its own is under way: a scan's probe attaches for a moment, and a launch that
///   says hello at that moment is told `busy`.
/// - **Off the caller's actor.** `scan()` is not isolated: reading journals from disk
///   never runs on the engine's actor.
public struct BrokerScanner: Sendable {
    /// The most entries one scan judges, in the order of their names.
    public static let maxFolders = 1_024
    /// The most sockets probed at a time.
    public static let maxConcurrentProbes = 8

    let paths: BrokerPaths
    let connect: BrokerConnect
    let build: String
    let clock: BrokerClock
    let probeTimeout: Duration
    let journal: JournalLimits
    let isRunning: @Sendable (ProcessIdentity) -> Bool
    let isLocked: @Sendable (URL) -> Bool

    public init(
        paths: BrokerPaths, connect: @escaping BrokerConnect = BrokerLink.connect, build: String, clock: BrokerClock = .live,
        probeTimeout: Duration = .seconds(5), journal: JournalLimits = .init(),
        isRunning: @escaping @Sendable (ProcessIdentity) -> Bool = BrokerScanner.isRunning,
        isLocked: @escaping @Sendable (URL) -> Bool = BrokerScanner.isLocked
    ) {
        self.paths = paths
        self.connect = connect
        self.build = BrokerLauncher.buildName(build)
        self.clock = clock
        self.probeTimeout = probeTimeout
        self.journal = journal
        self.isRunning = isRunning
        self.isLocked = isLocked
    }

    /// One result per entry of `<data>/agents`, in the order of their names. Sockets and
    /// hidden files are not entries. Nothing when the folder is not a private directory of
    /// this user. Entries beyond `maxFolders` are left out; `report()` names them.
    public func scan() async -> [BrokerScan] {
        await report().entries
    }

    /// The scan, with the entries that were left out. An `agents` folder that is there and
    /// cannot be judged (another mode or owner, a link, a listing that fails) is
    /// `unreadable`: unlike a missing one, it says nothing about which sessions have brokers.
    public func report() async -> BrokerScanReport {
        guard SystemJournalFiles.isPrivateDirectory(paths.agents.path), let listed = try? SystemJournalFiles().list(paths.agents) else {
            // Only a folder that is certainly not there says that no session has a broker.
            var info = stat()
            let missing = lstat(paths.agents.path, &info) != 0 && errno == ENOENT
            return BrokerScanReport(entries: [], unjudged: [], unreadable: !missing)
        }
        let names = listed.filter { !$0.hasSuffix(".sock") && !$0.hasPrefix(".") }.sorted()
        let judged = Array(names.prefix(Self.maxFolders))
        var found: [BrokerScan] = []
        for start in stride(from: 0, to: judged.count, by: Self.maxConcurrentProbes) {
            let batch = judged[start..<min(start + Self.maxConcurrentProbes, judged.count)]
            found += await withTaskGroup(of: (Int, BrokerScan).self) { group in
                for (index, name) in batch.enumerated() {
                    group.addTask { (index, await judge(name)) }
                }
                var results: [(Int, BrokerScan)] = []
                for await result in group { results.append(result) }
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        return BrokerScanReport(entries: found, unjudged: Array(names.dropFirst(judged.count)))
    }

    /// One session's entry, judged like a scan judges it, and nothing else in `agents` is
    /// looked at: no other session's broker is probed. Nil when the session has no folder,
    /// or there is no `agents` folder at all. When `agents` is there and is not a private
    /// directory of this user (another mode, owner, or a link), nothing in it can be judged:
    /// `unreachable`, so nothing is started, stopped or deleted on a guess.
    public func scan(sessionId: String) async -> BrokerScan? {
        guard let folder = try? paths.folder(sessionId) else { return nil }
        var info = stat()
        guard lstat(paths.agents.path, &info) == 0 else { return nil }
        guard SystemJournalFiles.isPrivateDirectory(paths.agents.path) else { return .unreachable(sessionId: sessionId, meta: nil) }
        guard lstat(folder.path, &info) == 0 else { return nil }
        return await judge(sessionId)
    }

    // MARK: One entry

    private enum Meta {
        case missing, unusable
        case found(BrokerMeta)
    }

    /// What a probe of a session's socket learned.
    enum Probe: Equatable, Sendable {
        /// A broker answered: with a welcome for this session, or `busy`.
        case answered
        case unsupported
        /// A welcome for another session.
        case stranger
        /// Nothing usable: no answer in time, a close, or a connect error that says nothing.
        case unclear
        case gone
        /// The other end runs as another user, or the path cannot be a broker's socket.
        case rejected
    }

    private func judge(_ name: String) async -> BrokerScan {
        guard let folder = try? paths.folder(name), let socket = try? paths.socket(name),
              SystemJournalFiles.isPrivateDirectory(folder.path)
        else { return .invalid(folder: name) }
        var meta: BrokerMeta?
        switch Self.meta(in: folder, sessionId: name) {
        case .unusable: return .invalid(folder: name)
        case .missing: break
        case .found(let found): meta = found
        }
        switch await probe(socket, sessionId: name) {
        case .answered:
            // A broker writes its `meta.json` while it starts: read it again.
            if meta == nil, case .found(let found) = Self.meta(in: folder, sessionId: name) { meta = found }
            return meta.map { .live(sessionId: name, meta: $0) } ?? .unreachable(sessionId: name, meta: nil)
        case .unsupported:
            return meta.map { .incompatible(sessionId: name, meta: $0) } ?? .unreachable(sessionId: name, meta: nil)
        case .unclear:
            return .unreachable(sessionId: name, meta: meta)
        case .stranger, .rejected:
            return .invalid(folder: name)
        case .gone:
            // A process that holds the folder without a socket still owns its agent.
            if isLocked(folder) { return .unreachable(sessionId: name, meta: meta) }
            let agent = meta?.agent.flatMap { isRunning($0) ? $0 : nil }
            return .dead(sessionId: name, meta: meta, replay: JournalReader.read(directory: folder, limits: journal), agentAlive: agent)
        }
    }

    private static func meta(in folder: URL, sessionId: String) -> Meta {
        let url = folder.appendingPathComponent(BrokerPaths.metaName, isDirectory: false)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        guard let meta = BrokerMeta.read(url, expecting: sessionId) else { return .unusable }
        return .found(meta)
    }

    /// Says hello on the socket and reads the first answer, within `probeTimeout`. The
    /// connection is closed again: a probe attaches to nothing.
    func probe(_ socket: URL, sessionId: String) async -> Probe {
        let (connect, build) = (connect, build)
        let probe = await BrokerDeadline.first(within: probeTimeout, clock: clock) {
            await Self.ask(socket, sessionId: sessionId, build: build, connect: connect)
        }
        return probe ?? .unclear
    }

    private static func ask(_ socket: URL, sessionId: String, build: String, connect: BrokerConnect) async -> Probe {
        let link: BrokerLink
        do {
            link = try await connect(socket)
        } catch {
            switch error {
            case .gone: return .gone
            case .rejected: return .rejected
            case .failed: return .unclear
            }
        }
        defer { link.close() }
        link.send(.hello(protocols: Array(BrokerProtocol.supported), build: build, afterSeq: nil))
        // A probe that ran out of time ends its read by closing the connection.
        let first = await withTaskCancellationHandler(operation: link.next, onCancel: link.close)
        switch first {
        case .welcome(let welcome)?: return welcome.sessionId == sessionId ? .answered : .stranger
        case .busy?: return .answered
        case .unsupported?: return .unsupported
        default: return .unclear
        }
    }

    // MARK: The system

    /// Whether the process `identity` names still runs: the same pid with the same group
    /// and the same start time. A pid that was given to another program does not match.
    @Sendable public static func isRunning(_ identity: ProcessIdentity) -> Bool {
        identity.pid > 1 && AgentBroker.identity(of: identity.pid) == identity
    }

    /// Whether a process holds the lock of a session's folder (`BrokerMain.lockName`): a
    /// broker that runs. The kernel drops the lock with the process, so a dead broker never
    /// holds it. A lock file that cannot be opened or tried counts as held: an entry is
    /// never called dead because a check failed.
    @Sendable public static func isLocked(_ folder: URL) -> Bool {
        let path = folder.appendingPathComponent(BrokerMain.lockName, isDirectory: false).path
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno != ENOENT }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0 else { return true }
        flock(descriptor, LOCK_UN)
        return false
    }
}
