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
    /// A broker is there and cannot be used: it speaks none of this build's protocol
    /// versions, or it holds the folder without listening. It is drained: stopped by the
    /// identity in `meta`, then read as a dead one.
    case incompatible(sessionId: String, meta: BrokerMeta)
    /// Not a session's folder, or one that cannot be trusted. Nothing in it was read
    /// beyond `meta.json`. `folder` is a file name: untrusted text.
    case invalid(folder: String)
}

/// Sorts what is in `<data>/agents` at the host's start (spec §6a.2, start-up step 1).
///
/// - **Confined.** Only entries of the private `agents` folder are looked at. An entry must
///   be named like a session id and be a private directory of this user, not a link.
///   `meta.json` must name that same session. Nothing a file says is run.
/// - **Dead means certain.** A session is `dead` only when connecting fails with "nobody
///   listens" and no process holds the folder's lock. Whatever else goes wrong, the entry
///   is `live`, `incompatible` or `invalid`, and nobody deletes or reaps on a guess.
/// - **Bounded.** One probe waits at most `probeTimeout` on the injected clock, and at most
///   `maxFolders` entries are judged.
public struct BrokerScanner: Sendable {
    /// The most entries one scan judges, in the order of their names.
    public static let maxFolders = 1_024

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
    /// this user.
    public func scan() async -> [BrokerScan] {
        guard SystemJournalFiles.isPrivateDirectory(paths.agents.path), let names = try? SystemJournalFiles().list(paths.agents) else {
            return []
        }
        var found: [BrokerScan] = []
        for name in names.filter({ !$0.hasSuffix(".sock") && !$0.hasPrefix(".") }).sorted().prefix(Self.maxFolders) {
            found.append(await judge(name))
        }
        return found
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
        /// Something accepted the connection and said nothing that can be used.
        case unclear
        case gone
        /// The socket cannot be connected to, and that does not mean nobody listens.
        case refused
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
        case .answered, .unclear:
            // A broker writes its `meta.json` before its agent starts: read it again.
            if meta == nil, case .found(let found) = Self.meta(in: folder, sessionId: name) { meta = found }
            return meta.map { .live(sessionId: name, meta: $0) } ?? .invalid(folder: name)
        case .unsupported:
            return meta.map { .incompatible(sessionId: name, meta: $0) } ?? .invalid(folder: name)
        case .refused:
            return .invalid(folder: name)
        case .gone:
            // A broker that holds the folder without a socket still owns its agent.
            if isLocked(folder) { return meta.map { .incompatible(sessionId: name, meta: $0) } ?? .invalid(folder: name) }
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
            return error == .gone ? .gone : .refused
        }
        defer { link.close() }
        link.send(.hello(protocols: Array(BrokerProtocol.supported), build: build, afterSeq: nil))
        // A probe that ran out of time ends its read by closing the connection.
        let first = await withTaskCancellationHandler(operation: link.next, onCancel: link.close)
        switch first {
        case .welcome(let welcome)?: return welcome.sessionId == sessionId ? .answered : .unclear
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
