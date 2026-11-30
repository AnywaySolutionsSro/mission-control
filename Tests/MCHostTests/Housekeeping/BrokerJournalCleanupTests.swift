import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A brokers' `agents` folder in a temporary place, with session folders made like a
/// broker makes them: private, with a `meta.json` and a journal file.
struct OldJournals {
    /// A pid macOS never gives out (the highest is 99 998): certainly gone.
    static let gone = ProcessIdentity(pid: 99_999, pgid: 99_999, startedAt: Date(timeIntervalSince1970: 1_790_000_100))
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let storeMade = now.addingTimeInterval(-365 * 86_400)
    let base = realTemporaryDirectory() + "/mc-jn-" + UUID().uuidString.prefix(6)
    var root: String { base + "/agents" }

    init(root mode: mode_t = 0o700) throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        chmod(root, mode)
    }

    /// A session id with hex letters, whose first twelve digits (its socket's name) differ per index.
    static func id(_ index: Int) -> String {
        String(format: "a%07x-00cd-4000-8000-0000000000ef", index)
    }

    static func meta(
        _ sessionId: String, broker: ProcessIdentity = gone, agent: ProcessIdentity? = gone, final: Bool = true
    ) -> BrokerMeta {
        BrokerMeta(
            sessionId: sessionId, build: "dev", protocol: 1, broker: broker, agent: agent, agentExecutable: "/bin/sh",
            journalVersion: 1, final: final)
    }

    /// A session's folder named `name`, holding `meta` (when given) and a journal file, made
    /// and last changed `age` seconds before `now`.
    @discardableResult
    func session(_ name: String, meta: BrokerMeta?, age: TimeInterval = 30 * 86_400, at place: String? = nil) throws -> String {
        let folder = place ?? root + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0o700)
        if let meta { try meta.write(to: URL(fileURLWithPath: folder + "/meta.json")) }
        try Data(count: 512).write(to: URL(fileURLWithPath: folder + "/journal-0000000001.jsonl"))
        self.age(folder, by: age)
        return folder
    }

    func age(_ path: String, by seconds: TimeInterval) {
        let when = Self.now.addingTimeInterval(-seconds)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            try? FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: path + "/" + name)
        }
        try? FileManager.default.setAttributes([.creationDate: when, .modificationDate: when], ofItemAtPath: path)
    }

    func facts(live: Set<String> = [], storeMade: Date? = storeMade) -> JournalFacts {
        JournalFacts(root: root, liveSessions: live, now: Self.now, storeCreatedAt: storeMade)
    }

    func listed(live: Set<String> = [], storeMade: Date? = storeMade) -> [String] {
        OwnedCaches.brokerJournals(facts(live: live, storeMade: storeMade)).map(\.path)
    }

    func cleanUp() {
        chmod(root, 0o700)
        try? FileManager.default.removeItem(atPath: base)
    }
}

@Suite struct BrokerJournalCleanupTests {
    typealias F = OldJournals

    @Test func anEndedBrokersJournalOverAWeekOldIsListedAsABrokerJournal() throws {
        let f = try F()
        defer { f.cleanUp() }
        let path = try f.session(F.id(1), meta: F.meta(F.id(1)))
        let entries = OwnedCaches.brokerJournals(root: f.root, liveBrokerSessions: [], now: F.now, storeCreatedAt: F.storeMade)
        #expect(entries.map(\.path) == [path])
        #expect(entries.first?.cleanupClass == .brokerJournal && entries.first?.root == f.root)
        #expect(entries.first?.olderThan == OwnedCaches.journalQuiet && entries.first?.label == OwnedCaches.journalLabel)
        #expect(CleanupClass.brokerJournal.removal == .permanent)
    }

    @Test func aMetaWithoutAnAgentCountsOnlyWithARecordedExit() throws {
        let f = try F()
        defer { f.cleanUp() }
        // Written before the agent started, and nothing since: the agent may be starting.
        let starting = try f.session(F.id(1), meta: F.meta(F.id(1), agent: nil, final: false))
        #expect(f.listed().isEmpty)
        // The broker marked the journal final: the agent never started, or it ended.
        let final = try f.session(F.id(2), meta: F.meta(F.id(2), agent: nil, final: true))
        #expect(f.listed() == [final])
        // The journal holds an exit, though the last `meta.json` did not say so.
        var journal = try Journal(
            directory: URL(fileURLWithPath: starting), limits: .init(), ephemeralPrefixes: [], files: SystemJournalFiles()) { F.now }
        try journal.finish(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: ""))
        f.age(starting, by: 30 * 86_400)
        #expect(f.listed() == [starting, final])
    }

    @Test func aJournalYoungerThanAWeekIsNotListed() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.session(F.id(1), meta: F.meta(F.id(1)), age: 7 * 86_400 - 60)
        #expect(f.listed().isEmpty)
        let fresh = try f.session(F.id(2), meta: F.meta(F.id(2)))
        // One file written lately makes the whole journal recent.
        try FileManager.default.setAttributes([.modificationDate: F.now], ofItemAtPath: fresh + "/journal-0000000001.jsonl")
        #expect(f.listed().isEmpty)
        let week = try f.session(F.id(3), meta: F.meta(F.id(3)), age: 7 * 86_400)
        #expect(f.listed() == [week])
        // An age walk that runs out of time reads as not quiet.
        var hurried = f.facts()
        hurried.deadline = .distantPast
        #expect(OwnedCaches.journal(named: F.id(3), hurried) == nil)
    }

    @Test func aStoredSessionsJournalIsNeverListedInEitherCase() throws {
        let f = try F()
        defer { f.cleanUp() }
        let upper = try f.session(F.id(1).uppercased(), meta: F.meta(F.id(1).uppercased()))
        let lower = try f.session(F.id(2), meta: F.meta(F.id(2)))
        #expect(f.listed() == [upper, lower])
        #expect(f.listed(live: [F.id(1)]) == [lower])
        #expect(f.listed(live: [F.id(2).uppercased()]) == [upper])
    }

    @Test func aHeldLockKeepsTheJournal() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let locked = try f.session(F.id(1), meta: F.meta(F.id(1)))
        var lock: HostLock? = try HostLock.acquire(at: URL(fileURLWithPath: locked + "/" + BrokerMain.lockName))
        f.age(locked, by: 30 * 86_400)
        #expect(f.listed().isEmpty)
        lock = nil
        // (The kernel drops the lock with the descriptor, which closes soon after.)
        #expect(lock == nil)
        #expect(await eventually { f.listed() == [locked] })
    }

    @Test func aBrokerOrAgentThatMayStillRunKeepsTheJournal() throws {
        let f = try F()
        defer { f.cleanUp() }
        let running = AgentBroker.identity(of: getpid())
        try f.session(F.id(1), meta: F.meta(F.id(1), broker: running))
        #expect(f.listed().isEmpty)
        try f.session(F.id(2), meta: F.meta(F.id(2), agent: running))
        #expect(f.listed().isEmpty)
        // With the processes judged gone, both are listed: nothing else kept them.
        var blind = f.facts()
        blind.isGone = { _ in true }
        #expect(OwnedCaches.brokerJournals(blind).map(\.path) == [f.root + "/" + F.id(1), f.root + "/" + F.id(2)])
    }

    @Test func aProcessIsGoneOnlyWhenItsPidIsFreeOrItsStartDiffers() {
        let recorded = F.gone
        let later = recorded.startedAt.addingTimeInterval(1)
        func gone(_ code: Int32, _ start: Date?, _ identity: ProcessIdentity = recorded) -> Bool {
            OwnedCaches.isCertainlyGone(identity, signal: { _ in code }, startTime: { _ in start })
        }
        #expect(gone(ESRCH, nil))
        #expect(gone(0, later) && gone(EPERM, later))
        #expect(!gone(0, recorded.startedAt) && !gone(EPERM, recorded.startedAt))
        // There, and its start cannot be read: kept.
        #expect(!gone(0, nil) && !gone(EPERM, nil))
        // Any other answer from `kill` says nothing.
        #expect(!gone(EINVAL, later))
        // An identity recorded without a start time cannot be told from a new process.
        #expect(!gone(0, later, ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Date(timeIntervalSince1970: 0))))
        // The system: this process is there, and no process has pid 99 999.
        #expect(!OwnedCaches.isCertainlyGone(AgentBroker.identity(of: getpid())))
        #expect(OwnedCaches.isCertainlyGone(recorded))
    }

    @Test func aJournalWhoseMetaCannotBeReadIsNeverListed() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.session(F.id(1), meta: nil)
        #expect(f.listed().isEmpty, "no meta.json")
        let garbage = try f.session(F.id(2), meta: nil)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: garbage + "/meta.json"))
        f.age(garbage, by: 30 * 86_400)
        #expect(f.listed().isEmpty, "not JSON")
        try f.session(F.id(3), meta: F.meta(F.id(4)))
        #expect(f.listed().isEmpty, "about another session")
        let unsafe = ProcessIdentity(pid: 1, pgid: 1, startedAt: F.gone.startedAt)
        try f.session(F.id(5), meta: F.meta(F.id(5), broker: unsafe))
        #expect(f.listed().isEmpty, "a pid that cannot be acted on")
        let open = try f.session(F.id(6), meta: F.meta(F.id(6)))
        chmod(open, 0o755)
        #expect(f.listed().isEmpty, "a folder that is not private")
    }

    @Test func aJournalOlderThanTheStoreIsKept() throws {
        let f = try F()
        defer { f.cleanUp() }
        let path = try f.session(F.id(1), meta: F.meta(F.id(1)))
        // The store's file was made after the journal (made again, empty): kept.
        #expect(f.listed(storeMade: F.now.addingTimeInterval(-10 * 86_400)).isEmpty)
        // When the store's file was made is not known: kept.
        #expect(f.listed(storeMade: nil).isEmpty)
        #expect(f.listed(storeMade: F.now.addingTimeInterval(-30 * 86_400)) == [path])
        #expect(OwnedCaches.birthTime(of: f.base + "/missing") == nil)
        #expect(OwnedCaches.birthTime(of: path) == F.now.addingTimeInterval(-30 * 86_400))
    }

    @Test func aLinkIsNeverListedNorFollowed() throws {
        let f = try F()
        defer { f.cleanUp() }
        // A real ended journal elsewhere, reached through a link named like a session.
        let elsewhere = try f.session(F.id(1), meta: F.meta(F.id(1)), at: f.base + "/elsewhere/" + F.id(1))
        try FileManager.default.createSymbolicLink(atPath: f.root + "/" + F.id(1), withDestinationPath: elsewhere)
        #expect(f.listed().isEmpty)
        // The agents folder itself reached through a link: nothing in it is listed.
        let real = try F()
        defer { real.cleanUp() }
        try real.session(F.id(2), meta: F.meta(F.id(2)))
        let linked = f.base + "/linked-agents"
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: real.root)
        #expect(OwnedCaches.brokerJournals(root: linked, liveBrokerSessions: [], now: F.now, storeCreatedAt: F.storeMade).isEmpty)
        #expect(real.listed() == [real.root + "/" + F.id(2)])
    }

    @Test func onlyFoldersNamedLikeASessionInAPrivateRootAreLooked() throws {
        let f = try F()
        defer { f.cleanUp() }
        for name in ["not-a-session", ".hidden", "-" + F.id(1).dropFirst(), F.id(1) + "x", "😀", "a\u{301}" + F.id(1).dropFirst()] {
            _ = try? f.session(name, meta: nil)
        }
        try Data().write(to: URL(fileURLWithPath: f.root + "/" + F.id(9)))
        #expect(f.listed().isEmpty)
        #expect(OwnedCaches.brokerJournals(root: f.base + "/missing", liveBrokerSessions: [], now: F.now, storeCreatedAt: F.storeMade).isEmpty)
        let shared = try F(root: 0o755)
        defer { shared.cleanUp() }
        try shared.session(F.id(1), meta: F.meta(F.id(1)))
        #expect(shared.listed().isEmpty)
    }

    /// Dot-files (socket locks among them) sort before every journal. They are dropped before
    /// the scan's cut, so a folder full of them still has its journals looked at.
    @Test func dotFilesNeverCrowdOutAJournal() throws {
        let f = try F()
        defer { f.cleanUp() }
        for index in 0..<BrokerScanner.maxFolders {
            #expect(FileManager.default.createFile(atPath: f.root + String(format: "/.held-%04d", index), contents: Data()))
        }
        let path = try f.session(F.id(1), meta: F.meta(F.id(1)))
        #expect(f.listed() == [path])
        // 1 024 socket locks that nothing uses: the journal is listed, and the locks are gone.
        let locks = (0..<BrokerScanner.maxFolders).map { SocketPathLock.path(forSocket: f.root + "/" + OwnedCaches.socketName(of: F.id($0 + 10))) }
        for lock in locks { #expect(FileManager.default.createFile(atPath: lock, contents: Data())) }
        #expect(f.listed() == [path])
        #expect(locks.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }

    @Test func oneScanListsABoundedNumber() throws {
        let f = try F()
        defer { f.cleanUp() }
        for index in 0..<(OwnedCaches.maxEntries + 2) {
            try f.session(F.id(index), meta: F.meta(F.id(index)))
        }
        #expect(f.listed().count == OwnedCaches.maxEntries)
    }
}
