import Darwin
import Foundation

/// What one look at the brokers' folder is judged by.
struct JournalFacts: Sendable {
    /// The brokers' folder, `BrokerPaths.agents`.
    let root: String
    /// The ids of the sessions the host has, lower case.
    let liveSessions: Set<String>
    let now: Date
    /// When the store's file was made; nil when that cannot be read, and then no journal is listed.
    let storeCreatedAt: Date?
    /// Age walks that run past this read as not quiet.
    var deadline = Date.distantFuture
    /// Whether the process an identity names has certainly ended (replaced in tests).
    var isGone: @Sendable (ProcessIdentity) -> Bool = { OwnedCaches.isCertainlyGone($0) }

    init(root: String, liveSessions: Set<String>, now: Date, storeCreatedAt: Date?, deadline: Date = .distantFuture) {
        self.root = root
        self.liveSessions = Set(liveSessions.map { $0.lowercased() })
        self.now = now
        self.storeCreatedAt = storeCreatedAt
        self.deadline = deadline
    }
}

/// What brokers that certainly ended leave in `<app data>/agents` (`CleanupClass.brokerJournal`):
/// a session's folder (its journal and `meta.json`) and its socket. Whatever cannot be
/// established keeps an entry.
extension OwnedCaches {
    static let journalLabel = "the journal of a removed session whose agent has ended, unused for a week"
    static let socketLabel = "the socket of a broker that has ended"
    static let socketSuffix = ".sock"
    /// Nothing in a journal, or a socket, may have changed for this long.
    static let journalQuiet: TimeInterval = 7 * 86_400

    /// The journals and sockets in `facts.root` that may be deleted now. A session's folder
    /// is listed when `journal(named:_:)` says so. A socket (`<12 hex>.sock`, a socket file
    /// of this user, unchanged for a week) is listed with its session's folder when every
    /// folder it belongs to is listed, or on its own when no folder and no stored session
    /// belongs to it and nobody listens on it. At most `BrokerScanner.maxFolders` names are looked at, and
    /// `maxEntries` of each listed.
    /// Lock files of socket paths that nothing uses are removed on the way
    /// (`SocketPathLock.removeUnused`): at most `BrokerScanner.maxFolders` of them a look.
    static func brokerJournals(_ facts: JournalFacts) -> [Entry] {
        guard let listed = listing(facts.root) else { return [] }
        for socket in SocketPathLock.socketNames(locked: listed).prefix(BrokerScanner.maxFolders) {
            SocketPathLock.removeUnused(socket: facts.root + "/" + socket)
        }
        let names = judged(listed)
        let folders = names.filter(BrokerPaths.isSessionId)
        let journals = folders.lazy.compactMap { journal(named: $0, facts) }.prefix(maxEntries)
        let sockets = names.filter { isSocketName($0) }.lazy.compactMap { socket(named: $0, folders: folders, facts) }.prefix(maxEntries)
        return Array(journals) + Array(sockets)
    }

    static func brokerJournals(root: String, liveBrokerSessions: Set<String>, now: Date, storeCreatedAt: Date?) -> [Entry] {
        brokerJournals(JournalFacts(root: root, liveSessions: liveBrokerSessions, now: now, storeCreatedAt: storeCreatedAt))
    }

    /// The one entry at `path`, judged again on its own; nil unless it is directly in
    /// `facts.root` and would be listed now.
    static func brokerJournal(at path: String, _ facts: JournalFacts) -> Entry? {
        let name = (path as NSString).lastPathComponent
        guard SafeRemover.isPlain(path), path == facts.root + "/" + name else { return nil }
        if BrokerPaths.isSessionId(name) { return SystemJournalFiles.isPrivateDirectory(facts.root) ? journal(named: name, facts) : nil }
        guard isSocketName(name), let listed = listing(facts.root) else { return nil }
        return socket(named: name, folders: judged(listed).filter(BrokerPaths.isSessionId), facts)
    }

    /// Every name in the brokers' folder; nil unless it is a private directory of this
    /// user, not a link.
    private static func listing(_ root: String) -> [String]? {
        guard SystemJournalFiles.isPrivateDirectory(root) else { return nil }
        return try? FileManager.default.contentsOfDirectory(atPath: root)
    }

    /// The names that are judged: no dot-file (socket locks among them), sorted, at most
    /// `BrokerScanner.maxFolders`. Dot-files sort first, so they are dropped before the cut:
    /// otherwise many of them would crowd out every journal and socket.
    static func judged(_ listed: [String]) -> [String] {
        Array(listed.filter { !$0.hasPrefix(".") }.sorted().prefix(BrokerScanner.maxFolders))
    }

    /// The folder `name` when every check holds:
    /// - it is not a session the host has (compared in any case);
    /// - its broker certainly ended (`hasEnded`);
    /// - it was made after the store's file, so a store made again (and empty) does not
    ///   make older sessions' journals look removed;
    /// - nothing in it changed for a week (`journalQuiet`, by a walk bounded by `facts.deadline`).
    static func journal(named name: String, _ facts: JournalFacts) -> Entry? {
        let path = facts.root + "/" + name
        guard !facts.liveSessions.contains(name.lowercased()), hasEnded(folder: path, sessionId: name, facts),
              let created = facts.storeCreatedAt, let born = birthTime(of: path), born >= created,
              let age = LeftoverScanner.age(of: path, at: facts.now, until: facts.deadline), age >= journalQuiet
        else { return nil }
        return Entry(path: path, olderThan: journalQuiet, label: journalLabel, root: facts.root, cleanupClass: .brokerJournal)
    }

    /// Whether the broker of the folder at `folder` certainly ended, and its agent with it:
    /// `meta.json` reads (`BrokerMeta.read`: a private folder, not a link, about that same
    /// session), no process holds the folder's lock, the broker is gone, and so is the agent.
    /// A `meta.json` without an agent was written before the agent started: it counts only
    /// when the broker recorded an exit (`final`, or an exit in the journal).
    private static func hasEnded(folder: String, sessionId: String, _ facts: JournalFacts) -> Bool {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        guard let meta = BrokerMeta.read(url.appendingPathComponent(BrokerPaths.metaName), expecting: sessionId),
              !BrokerScanner.isLocked(url), facts.isGone(meta.broker)
        else { return false }
        guard let agent = meta.agent else { return meta.final || JournalReader.read(directory: url, limits: JournalLimits())?.exit != nil }
        return facts.isGone(agent)
    }

    /// Whether the process `identity` names has certainly ended: no process has its pid
    /// (`kill` says `ESRCH`), or the one that has it started at another time than the one
    /// recorded. A process that is there and whose start cannot be read, or an identity
    /// recorded without a start time, is not gone.
    static func isCertainlyGone(
        _ identity: ProcessIdentity, signal: (Int32) -> Int32 = { kill($0, 0) == 0 ? 0 : errno },
        startTime: (Int32) -> Date? = Spawn.startTime(of:)
    ) -> Bool {
        let code = signal(identity.pid)
        if code == ESRCH { return true }
        guard code == 0 || code == EPERM, identity.startedAt.timeIntervalSince1970 > 0, let started = startTime(identity.pid) else {
            return false
        }
        return started != identity.startedAt
    }

    /// When the file or folder at `path` itself was made (`lstat`); nil when it cannot be read.
    static func birthTime(of path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let made = info.st_birthtimespec
        return Date(timeIntervalSince1970: TimeInterval(made.tv_sec) + TimeInterval(made.tv_nsec) / 1_000_000_000)
    }

    // MARK: Sockets

    /// `<12 lower-case hex digits>.sock`, as `BrokerPaths.socket` names them.
    static func isSocketName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        return bytes.count == 12 + socketSuffix.utf8.count && name.hasSuffix(socketSuffix)
            && bytes.prefix(12).allSatisfy { UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 || UInt8(ascii: "a")...UInt8(ascii: "f") ~= $0 }
    }

    /// The name of session `id`'s socket.
    static func socketName(of id: String) -> String {
        String(id.lowercased().filter { $0 != "-" }.prefix(12)) + socketSuffix
    }

    private static func socket(named name: String, folders: [String], _ facts: JournalFacts) -> Entry? {
        let path = facts.root + "/" + name
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
              facts.now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) >= journalQuiet
        else { return nil }
        let owners = folders.filter { socketName(of: $0) == name }
        // (A stored session's socket stays even without its folder: the session may start it again.)
        let isStored = facts.liveSessions.contains { socketName(of: $0) == name }
        // (A full backlog refuses a connect as nobody listening would: a held path lock says a broker may listen.)
        let isStale = owners.isEmpty
            ? !isStored && SocketPathLock.isFree(socket: path) && nobodyListens(path) : owners.allSatisfy { journal(named: $0, facts) != nil }
        guard isStale else { return nil }
        return Entry(path: path, olderThan: journalQuiet, label: socketLabel, root: facts.root, cleanupClass: .brokerJournal)
    }

    /// Whether connecting to the socket at `path` is refused: nothing listens on it, or a
    /// listener's backlog is full. Any other answer, or a path that cannot be a socket's, says
    /// someone may. Never enough alone: `socket(named:)` also asks for a free path lock.
    static func nobodyListens(_ path: String, makeStream: () throws -> Int32 = BrokerSocket.stream) -> Bool {
        // (A descriptor that could not be made fails to connect with EBADF: someone may listen.)
        let descriptor = (try? makeStream()) ?? -1
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let code = try? BrokerSocket.withAddress(path) { address, length in connect(descriptor, address, length) == 0 ? 0 : errno }
        return code == ECONNREFUSED
    }
}

extension SafeRemover {
    /// How often a socket's path lock is tried before a removal gives up: about 50 ms. A lock
    /// copied into a child for a moment (`posix_spawn`) is let go by then; a broker's is not.
    static let socketLockAttempts = 5

    /// Deletes the socket file at `path` for good: only a socket of this user, still
    /// `expected`, directly in the real path `root`, never through a link, and only while its
    /// path's lock is held here. A broker holds that lock while it starts and listens, so
    /// its socket is never removed: the lock is then `.failed(errno: EBUSY)`.
    static func removeSocket(at path: String, expected: Identity, inside root: String) throws(Failure) {
        let name = (path as NSString).lastPathComponent
        guard let realRoot = DiskScope.realPath(root), isPlain(path), path == realRoot + "/" + name else { throw .outside }
        let claim: SocketPathLock
        do {
            claim = try SocketPathLock.claim(socket: path, attempts: socketLockAttempts)
        } catch {
            throw .failed(errno: lockErrno(error))
        }
        // Its path's lock file goes with it, while it is still held here; also one the claim
        // just made, when this removal fails and no socket is there.
        defer { claim.removeFileIfUnused(socket: path) }
        let parent = open(realRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw .failed(errno: errno) }
        defer { close(parent) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
              Identity(device: info.st_dev, inode: info.st_ino) == expected
        else { throw .changed }
        guard unlinkat(parent, name, 0) == 0 else { throw .failed(errno: errno) }
    }

    /// What a socket path lock that could not be taken says: `EBUSY` when another process
    /// holds it or it is no lock file of ours, else the `errno` of the call that failed.
    private static func lockErrno(_ error: BrokerSocketError) -> Int32 {
        if case .system(_, let code) = error { return code }
        return EBUSY
    }
}
