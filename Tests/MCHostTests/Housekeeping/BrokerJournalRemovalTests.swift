import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

extension OldJournals {
    /// A socket file `name` in the root, `age` old. A listening one returns its descriptor;
    /// any other is closed at once and left behind, as a broker that died leaves it.
    @discardableResult
    func socket(_ name: String, listening: Bool = false, age: TimeInterval = 30 * 86_400) throws -> Int32? {
        let path = root + "/" + name
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(try BrokerSocket.withAddress(path) { bind(descriptor, $0, $1) } == 0)
        try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(-age)], ofItemAtPath: path)
        guard listening else {
            close(descriptor)
            return nil
        }
        listen(descriptor, 4)
        return descriptor
    }

    /// A scanner whose app data folder is the fixture's base, for the sessions in `live`.
    func scanner(live: Set<String> = [], known: Bool = true) -> LeftoverScanner {
        var scanner = LeftoverScanner(
            git: GitRunner(runner: SystemProcessRunner(), tools: GitTools(git: GitFixture.git, gh: nil, installs: GitFixture.installs)),
            scope: DiskScope(home: base, projects: [], appSupport: base, scratchRoot: base + "/scratch"), liveDirectories: [],
            now: Self.now, deadline: .distantFuture, liveSessionIds: live, sessionsKnown: known)
        scanner.storeCreatedAt = Self.storeMade
        return scanner
    }
}

@Suite struct BrokerJournalRemovalTests {
    typealias F = OldJournals

    @Test func aStaleSocketGoesWithItsJournalOrAloneWhenNobodyListens() throws {
        let f = try F()
        defer { f.cleanUp() }
        let (ended, live) = (F.id(1), F.id(2))
        try f.session(ended, meta: F.meta(ended))
        try f.session(live, meta: F.meta(live))
        try f.socket(OwnedCaches.socketName(of: ended))
        try f.socket(OwnedCaches.socketName(of: live))
        let journals = [f.root + "/" + ended]
        #expect(f.listed(live: [live]) == journals + [f.root + "/" + OwnedCaches.socketName(of: ended)])
        try f.socket("0123456789ab.sock")
        #expect(f.listed(live: [live, ended]) == [f.root + "/0123456789ab.sock"], "no folder, nobody listens")
        // A stored session's socket, its folder gone: kept.
        let stored = F.id(3)
        try f.socket(OwnedCaches.socketName(of: stored))
        #expect(f.listed(live: [live, ended, stored.uppercased()]) == [f.root + "/0123456789ab.sock"], "a stored session's")
        #expect(f.listed(live: [live, ended]).contains(f.root + "/" + OwnedCaches.socketName(of: stored)))
        let listener = try #require(try f.socket("0123456789ac.sock", listening: true))
        defer { close(listener) }
        try f.socket("0123456789ad.sock", age: 6 * 86_400)
        try Data().write(to: URL(fileURLWithPath: f.root + "/0123456789ae.sock"))
        try f.socket("0123456789AF.sock")
        try f.socket("0123456789a.sock")
        // Someone listens; changed in the last week; not a socket; not a socket's name.
        #expect(f.listed(live: [live, ended, stored]) == [f.root + "/0123456789ab.sock"])
    }

    @Test func aSocketIsCalledUnheardOnlyWhenConnectingIsRefused() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.socket("0123456789ab.sock")
        let listener = try #require(try f.socket("0123456789ac.sock", listening: true))
        defer { close(listener) }
        #expect(OwnedCaches.nobodyListens(f.root + "/0123456789ab.sock"))
        #expect(!OwnedCaches.nobodyListens(f.root + "/0123456789ac.sock"))
        #expect(!OwnedCaches.nobodyListens(f.root + "/missing.sock"))
        // No socket could be made to ask with (out of descriptors): someone may listen.
        #expect(!OwnedCaches.nobodyListens(f.root + "/0123456789ab.sock", makeStream: { throw CancellationError() }))
        #expect(!OwnedCaches.nobodyListens(f.root + "/" + String(repeating: "x", count: 120)))
        #expect(OwnedCaches.socketName(of: F.id(1).uppercased()) == "a000000100cd.sock")
    }

    @Test func oneEntryIsJudgedAgainOnItsOwn() throws {
        let f = try F()
        defer { f.cleanUp() }
        let journal = try f.session(F.id(1), meta: F.meta(F.id(1)))
        let socket = f.root + "/" + OwnedCaches.socketName(of: F.id(1))
        try f.socket(OwnedCaches.socketName(of: F.id(1)))
        #expect(OwnedCaches.brokerJournal(at: journal, f.facts())?.cleanupClass == .brokerJournal)
        #expect(OwnedCaches.brokerJournal(at: socket, f.facts())?.label == OwnedCaches.socketLabel)
        #expect(OwnedCaches.brokerJournal(at: journal, f.facts(live: [F.id(1)])) == nil)
        #expect(OwnedCaches.brokerJournal(at: socket, f.facts(live: [F.id(1)])) == nil)
        // Not directly in the root, not a plain path, not a name it lists.
        #expect(OwnedCaches.brokerJournal(at: f.base + "/" + F.id(1), f.facts()) == nil)
        #expect(OwnedCaches.brokerJournal(at: f.root + "/../agents/" + F.id(1), f.facts()) == nil)
        #expect(OwnedCaches.brokerJournal(at: f.root + "/meta.json", f.facts()) == nil)
        chmod(f.root, 0o755)
        #expect(OwnedCaches.brokerJournal(at: journal, f.facts()) == nil)
        #expect(OwnedCaches.brokerJournal(at: socket, f.facts()) == nil)
    }

    @Test func aSocketIsDeletedOnlyInsideItsRootAndOnlyWhileItIsTheSame() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.socket("0123456789ab.sock")
        let path = f.root + "/0123456789ab.sock"
        let identity = try #require(SafeRemover.identity(of: path))
        let other = SafeRemover.Identity(device: identity.device, inode: identity.inode + 1)
        #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.base) }
        #expect(throws: SafeRemover.Failure.outside) {
            try SafeRemover.removeSocket(at: f.root + "/./0123456789ab.sock", expected: identity, inside: f.root)
        }
        #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.base + "/no") }
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeSocket(at: path, expected: other, inside: f.root) }
        try Data().write(to: URL(fileURLWithPath: f.root + "/file.sock"))
        let file = try #require(SafeRemover.identity(of: f.root + "/file.sock"))
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeSocket(at: f.root + "/file.sock", expected: file, inside: f.root) }
        chmod(f.root, 0o500)
        #expect(throws: SafeRemover.Failure.failed(errno: EACCES)) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root) }
        chmod(f.root, 0o000)
        #expect(throws: SafeRemover.Failure.failed(errno: EACCES)) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root) }
        // Its path's lock can be taken, but the root cannot be opened to look: kept.
        chmod(f.root, 0o300)
        #expect(throws: SafeRemover.Failure.failed(errno: EACCES)) { try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root) }
        #expect(SafeRemover.identity(of: path) == identity)
        chmod(f.root, 0o700)
        try SafeRemover.removeSocket(at: path, expected: identity, inside: f.root)
        #expect(SafeRemover.identity(of: path) == nil)
    }

    @Test func aRemovalChecksTheJournalAgainAndKeepsItWhenTheFactsChanged() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (one, two) = (F.id(1), F.id(2))
        for id in [one, two] { try f.session(id, meta: F.meta(id)) }
        try f.socket(OwnedCaches.socketName(of: one))
        let live = Mutex<Set<String>>([])
        let known = Mutex(true)
        let cleaner = LeftoverCleaner(git: f.scanner().git, trash: { _ in nil }) {
            f.scanner(live: live.withLock { $0 }, known: known.withLock { $0 })
        }
        let found = f.scanner().caches()
        #expect(found.map(\.item.path) == [one, two, OwnedCaches.socketName(of: one)].map { f.root + "/" + $0 })
        #expect(found.allSatisfy { $0.cleanupClass == .brokerJournal && $0.project == f.root && $0.item.isSafe && $0.item.isAutomatic })
        // A broker took the lock after the scan.
        var lock: HostLock? = try HostLock.acquire(at: URL(fileURLWithPath: f.root + "/" + one + "/" + BrokerMain.lockName))
        f.age(f.root + "/" + one, by: 30 * 86_400)
        #expect(await cleaner.remove(found[0]) == .left(LeftoverCleaner.goneNote))
        #expect(await cleaner.remove(found[2]) == .left(LeftoverCleaner.goneNote))
        lock = nil
        // The session appeared after the scan.
        live.withLock { $0 = [two] }
        #expect(await cleaner.remove(found[1]) == .left(LeftoverCleaner.goneNote))
        // The sessions can no longer be read: nothing is judged removable.
        live.withLock { $0 = [] }
        known.withLock { $0 = false }
        #expect(await cleaner.remove(found[0]) == .left(LeftoverCleaner.goneNote))
        #expect(lock == nil)
        #expect([one, two].allSatisfy { FileManager.default.fileExists(atPath: f.root + "/" + $0 + "/meta.json") })
        // With the facts as they were, each goes for good: the folder, then its socket.
        known.withLock { $0 = true }
        #expect(await eventually { !BrokerScanner.isLocked(URL(fileURLWithPath: f.root + "/" + one)) })
        for leftover in found { #expect(await cleaner.remove(leftover) == .removed(.deleted, trashPath: nil)) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root).isEmpty)
    }

    // MARK: The engine

    /// An ended session's journal and socket, and a stored one's journal, under the rig's data folder.
    func journals(in r: HousekeepingRig) throws -> (agents: String, ended: String, live: String) {
        let agents = BrokerPaths(dataRoot: r.h.paths.root).agents.path
        try FileManager.default.createDirectory(atPath: agents, withIntermediateDirectories: true)
        chmod(agents, 0o700)
        let (ended, live) = (F.id(1), F.id(2))
        try r.session(live, status: .idle)
        for id in [ended, live] {
            let folder = agents + "/" + id
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            chmod(folder, 0o700)
            try F.meta(id).write(to: URL(fileURLWithPath: folder + "/meta.json"))
            try Data(count: 512).write(to: URL(fileURLWithPath: folder + "/journal-0000000001.jsonl"))
            r.age(folder)
        }
        let socket = agents + "/" + OwnedCaches.socketName(of: ended)
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(try BrokerSocket.withAddress(socket) { bind(descriptor, $0, $1) } == 0)
        close(descriptor)
        r.age(socket)
        return (agents, ended, live)
    }

    /// The store's file, made a year before the rig's clock.
    func storeFile(in r: HousekeepingRig) throws {
        try Data().write(to: r.h.paths.database)
        try FileManager.default.setAttributes([.creationDate: r.h.clock.now.addingTimeInterval(-365 * 86_400)], ofItemAtPath: r.h.paths.database.path)
    }

    @Test func aRunDeletesAnEndedBrokersJournalAndSocketForGoodAndLogsThem() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let (agents, ended, live) = try journals(in: r)
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        // When the store's file was made is not known: every journal stays.
        await r.tick(after: 601)
        #expect(r.exists(agents + "/" + ended + "/meta.json"))
        // The socket path's lock (a broker's, from its start) goes with the socket.
        let lock = SocketPathLock.path(forSocket: agents + "/" + OwnedCaches.socketName(of: ended))
        #expect(FileManager.default.createFile(atPath: lock, contents: Data()))
        try storeFile(in: r)
        await r.tick(after: 6 * 3600)
        #expect(!r.exists(lock))
        let socket = agents + "/" + OwnedCaches.socketName(of: ended)
        #expect(!r.exists(agents + "/" + ended) && SafeRemover.identity(of: socket) == nil)
        #expect(r.exists(agents + "/" + live + "/meta.json"))
        #expect(r.trash.withLock { $0 }.isEmpty)
        let cleanups = await r.h.engine.cleanups()
        #expect(cleanups.map(\.cleanupClass) == ["brokerJournal", "brokerJournal"])
        #expect(cleanups.allSatisfy { $0.outcome == .deleted })
        #expect(Set(cleanups.map(\.path)) == [agents + "/" + ended, socket])
        #expect(Set(cleanups.map(\.note)) == [OwnedCaches.journalLabel, OwnedCaches.socketLabel])
        // A journal is never offered to a client.
        #expect(stream.reports.allSatisfy { report in !report.items.contains { $0.path.hasPrefix(agents) } })
    }

    @Test func whileTheStoreCannotBeReadEveryJournalStays() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
        let (agents, ended, _) = try journals(in: r)
        try storeFile(in: r)
        await r.start()
        try r.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        await r.tick(after: 601)
        await r.tick(after: 7 * 3600)
        #expect(r.exists(agents + "/" + ended + "/meta.json"))
        #expect(await r.h.engine.cleanups().isEmpty)
    }
}
