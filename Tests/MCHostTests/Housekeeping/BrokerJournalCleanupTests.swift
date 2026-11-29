import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A brokers' `agents` folder in a temporary place, with session folders made like a
/// broker makes them: private, with a `meta.json` and a journal file.
struct OldJournals {
    static let gone = ProcessIdentity(pid: 31_001, pgid: 31_001, startedAt: Date(timeIntervalSince1970: 1_790_000_100))
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    let base = realTemporaryDirectory() + "/mc-journals-" + UUID().uuidString.prefix(8)
    var root: String { base + "/agents" }

    init(root mode: mode_t = 0o700) throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        chmod(root, mode)
    }

    static func id(_ index: Int) -> String {
        String(format: "00000000-0000-4000-8000-%012d", index)
    }

    static func meta(_ sessionId: String, broker: ProcessIdentity = gone, agent: ProcessIdentity? = gone) -> BrokerMeta {
        BrokerMeta(
            sessionId: sessionId, build: "dev", protocol: 1, broker: broker, agent: agent, agentExecutable: "/bin/sh",
            journalVersion: 1, final: true)
    }

    /// A session's folder named `name`, holding `meta` (when given) and a journal file, all
    /// `age` seconds old by `now`.
    @discardableResult
    func session(
        _ name: String, meta: BrokerMeta?, age: TimeInterval = 30 * 86_400, at place: String? = nil
    ) throws -> String {
        let folder = place ?? root + "/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0o700)
        if let meta { try meta.write(to: URL(fileURLWithPath: folder + "/meta.json")) }
        try Data(count: 512).write(to: URL(fileURLWithPath: folder + "/journal-0000000001.jsonl"))
        self.age(folder, by: age)
        return folder
    }

    func age(_ folder: String, by seconds: TimeInterval) {
        let old = [FileAttributeKey.modificationDate: Self.now.addingTimeInterval(-seconds)]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
            try? FileManager.default.setAttributes(old, ofItemAtPath: folder + "/" + name)
        }
        try? FileManager.default.setAttributes(old, ofItemAtPath: folder)
    }

    func listed(live: Set<String> = []) -> [String] {
        OwnedCaches.brokerJournals(root: root, liveBrokerSessions: live, now: Self.now).map(\.path)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(atPath: base)
    }
}

@Suite struct BrokerJournalCleanupTests {
    typealias F = OldJournals

    @Test func anEndedBrokersJournalOverAWeekOldIsListedAsABrokerJournal() throws {
        let f = try F()
        defer { f.cleanUp() }
        let path = try f.session(F.id(1), meta: F.meta(F.id(1)))
        // An agent that never started has no process to be alive.
        let unstarted = try f.session(F.id(2), meta: F.meta(F.id(2), agent: nil))
        let entries = OwnedCaches.brokerJournals(root: f.root, liveBrokerSessions: [], now: F.now)
        #expect(entries.map(\.path) == [path, unstarted])
        #expect(entries.allSatisfy {
            $0.cleanupClass == .brokerJournal && $0.root == f.root && $0.olderThan == CleanupClass.weekQuiet
                && $0.label == OwnedCaches.journalLabel
        })
        #expect(CleanupClass.brokerJournal.removal == .permanent)
    }

    @Test func aJournalYoungerThanAWeekIsNotListed() throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.session(F.id(1), meta: F.meta(F.id(1)), age: 7 * 86_400 - 60)
        let fresh = try f.session(F.id(2), meta: F.meta(F.id(2)))
        // One file written lately makes the whole journal recent.
        try FileManager.default.setAttributes([.modificationDate: F.now], ofItemAtPath: fresh + "/journal-0000000001.jsonl")
        #expect(f.listed().isEmpty)
        try f.session(F.id(3), meta: F.meta(F.id(3)), age: 7 * 86_400)
        #expect(f.listed() == [f.root + "/" + F.id(3)])
    }

    @Test func aJournalWhoseBrokerMayBeAliveIsNeverListed() throws {
        let f = try F()
        defer { f.cleanUp() }
        let running = AgentBroker.identity(of: getpid())
        // The host still has the session (in any case of its id).
        try f.session(F.id(1), meta: F.meta(F.id(1)))
        try f.session(F.id(2).uppercased(), meta: F.meta(F.id(2).uppercased()))
        // A broker holds the folder's lock.
        let locked = try f.session(F.id(3), meta: F.meta(F.id(3)))
        let lock = try HostLock.acquire(at: URL(fileURLWithPath: locked + "/" + BrokerMain.lockName))
        f.age(locked, by: 30 * 86_400)
        // The broker or the agent `meta.json` names still runs.
        try f.session(F.id(4), meta: F.meta(F.id(4), broker: running))
        try f.session(F.id(5), meta: F.meta(F.id(5), agent: running))
        #expect(f.listed(live: [F.id(1), F.id(2)]).isEmpty)
        withExtendedLifetime(lock) {}
    }

    @Test func aJournalWhoseMetaCannotBeReadIsNeverListed() throws {
        let f = try F()
        defer { f.cleanUp() }
        // No `meta.json`, one that is not JSON, one about another session, one with a pid
        // that cannot be acted on, and a folder that is not private.
        try f.session(F.id(1), meta: nil)
        let garbage = try f.session(F.id(2), meta: nil)
        try Data("not json".utf8).write(to: URL(fileURLWithPath: garbage + "/meta.json"))
        f.age(garbage, by: 30 * 86_400)
        try f.session(F.id(3), meta: F.meta(F.id(4)))
        let unsafe = ProcessIdentity(pid: 1, pgid: 1, startedAt: F.gone.startedAt)
        try f.session(F.id(5), meta: F.meta(F.id(5), broker: unsafe))
        let open = try f.session(F.id(6), meta: F.meta(F.id(6)))
        chmod(open, 0o755)
        #expect(f.listed().isEmpty)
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
        #expect(OwnedCaches.brokerJournals(root: linked, liveBrokerSessions: [], now: F.now).isEmpty)
        #expect(real.listed() == [real.root + "/" + F.id(2)])
    }

    @Test func onlyFoldersNamedLikeASessionInAPrivateRootAreLooked() throws {
        let f = try F()
        defer { f.cleanUp() }
        for name in ["not-a-session", ".hidden", "..", "-" + F.id(1).dropFirst(), F.id(1) + "x", "😀"] {
            _ = try? f.session(name, meta: nil)
        }
        try Data().write(to: URL(fileURLWithPath: f.root + "/0000000000000001.sock"))
        try Data().write(to: URL(fileURLWithPath: f.root + "/" + F.id(9)))
        #expect(f.listed().isEmpty)
        #expect(OwnedCaches.brokerJournals(root: f.base + "/missing", liveBrokerSessions: [], now: F.now).isEmpty)
        let shared = try F(root: 0o755)
        defer { shared.cleanUp() }
        try shared.session(F.id(1), meta: F.meta(F.id(1)))
        #expect(shared.listed().isEmpty)
    }

    @Test func oneScanListsABoundedNumber() throws {
        let f = try F()
        defer { f.cleanUp() }
        for index in 0..<(OwnedCaches.maxEntries + 2) {
            try f.session(F.id(index), meta: F.meta(F.id(index)))
        }
        #expect(f.listed().count == OwnedCaches.maxEntries)
    }

    @Test func aRunDeletesAnEndedBrokersJournalForGoodAndLogsIt() async throws {
        let r = try await HousekeepingRig()
        defer { r.cleanup() }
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
        await r.start()
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        await r.tick(after: 601)
        #expect(!r.exists(agents + "/" + ended) && r.exists(agents + "/" + live + "/meta.json"))
        #expect(r.trash.withLock { $0 }.isEmpty)
        let cleanups = await r.h.engine.cleanups()
        #expect(cleanups.map(\.cleanupClass) == ["brokerJournal"] && cleanups.first?.outcome == .deleted)
        #expect(cleanups.first?.path == agents + "/" + ended && cleanups.first?.note == OwnedCaches.journalLabel)
        // A journal is never offered to a client.
        #expect(stream.reports.allSatisfy { report in !report.items.contains { $0.path.hasPrefix(agents) } })
    }
}
