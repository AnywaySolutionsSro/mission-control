import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A data root with session folders the test builds by hand, and brokers that answer on
/// some of their sockets.
final class ScanFixture: Sendable {
    static let live = "0a000000-0000-4000-8000-000000000000"
    static let finished = "0b000000-0000-4000-8000-000000000000"
    static let orphaned = "0c000000-0000-4000-8000-000000000000"
    static let old = "0d000000-0000-4000-8000-000000000000"
    static let other = "0e000000-0000-4000-8000-000000000000"
    static let brokerIdentity = ProcessIdentity(pid: 31_001, pgid: 31_001, startedAt: Date(timeIntervalSince1970: 1_790_000_100))
    static let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")

    let root: BrokerRoot
    let paths: BrokerPaths
    let clock = ManualBrokerClock()
    private let state = Mutex<(brokers: [String: FakeBroker], failures: [String: BrokerConnectFailure], asked: [String])>(([:], [:], []))

    init() throws {
        root = try BrokerRoot()
        paths = BrokerPaths(dataRoot: root.url)
        try FileManager.default.createDirectory(at: paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    /// The sockets a scan tried to connect to.
    var asked: [String] { state.withLock { $0.asked } }

    func scanner(
        isRunning: @escaping @Sendable (ProcessIdentity) -> Bool = BrokerScanner.isRunning,
        isLocked: @escaping @Sendable (URL) -> Bool = BrokerScanner.isLocked
    ) -> BrokerScanner {
        BrokerScanner(
            paths: paths,
            connect: { [self] socket async throws(BrokerConnectFailure) in
                let (broker, failure) = state.withLock { state in
                    state.asked.append(socket.lastPathComponent)
                    return (state.brokers[socket.path], state.failures[socket.path])
                }
                if let failure { throw failure }
                guard let broker else { throw .gone }
                return try await broker.connect(socket)
            }, build: FakeBroker.build, clock: clock.clock, probeTimeout: .seconds(5), isRunning: isRunning, isLocked: isLocked)
    }

    /// A broker that answers on the session's socket.
    @discardableResult
    func serve(_ sessionId: String) throws -> FakeBroker {
        let broker = FakeBroker()
        broker.setWelcome(
            BrokerWelcome(
                protocol: 1, build: FakeBroker.build, sessionId: sessionId, agent: FakeBroker.agent, firstSeq: 1, lastSeq: 0, agentRunning: true))
        let socket = try paths.socket(sessionId).path
        state.withLock { $0.brokers[socket] = broker }
        return broker
    }

    func failConnect(_ sessionId: String, with failure: BrokerConnectFailure) throws {
        let socket = try paths.socket(sessionId).path
        state.withLock { $0.failures[socket] = failure }
    }

    func folder(_ name: String) -> URL { paths.agents.appendingPathComponent(name, isDirectory: true) }

    @discardableResult
    func makeFolder(_ name: String, mode: mode_t = 0o700) throws -> URL {
        try FileManager.default.createDirectory(at: folder(name), withIntermediateDirectories: false)
        chmod(folder(name).path, mode)
        return folder(name)
    }

    func meta(_ sessionId: String, agent: ProcessIdentity? = nil, final: Bool = false) -> BrokerMeta {
        BrokerMeta(
            sessionId: sessionId, build: FakeBroker.build, protocol: 1, broker: Self.brokerIdentity, agent: agent, agentExecutable: "/bin/sh",
            journalVersion: 1, final: final)
    }

    /// A session's folder with a `meta.json` and, when there are lines, a journal.
    @discardableResult
    func makeSession(
        _ sessionId: String, in name: String? = nil, agent: ProcessIdentity? = nil, lines: [String] = [], exit: AgentExit? = nil
    ) throws -> BrokerMeta {
        let folder = try makeFolder(name ?? sessionId)
        let meta = meta(sessionId, agent: agent, final: exit != nil)
        try meta.write(to: folder.appendingPathComponent("meta.json"))
        try Self.journal(in: folder, lines: lines, exit: exit)
        return meta
    }

    static func journal(in folder: URL, lines: [String], exit: AgentExit?) throws {
        guard !lines.isEmpty || exit != nil else { return }
        var journal = try Journal(directory: folder, limits: .init(), ephemeralPrefixes: [], files: SystemJournalFiles()) { FakeBroker.now }
        for line in lines { _ = try journal.append(.agentToHost, line: Data(line.utf8), id: nil) }
        if let exit { try journal.finish(exit) }
    }

    func cleanUp() { root.cleanUp() }
}

extension BrokerScan {
    enum Kind: Equatable {
        case live, dead, incompatible, unreachable, invalid
    }

    var kind: Kind {
        switch self {
        case .live: .live
        case .dead: .dead
        case .incompatible: .incompatible
        case .unreachable: .unreachable
        case .invalid: .invalid
        }
    }

    var agentAlive: ProcessIdentity? {
        if case .dead(_, _, _, let agent) = self { return agent }
        return nil
    }
}

@Suite(.realProcesses) struct BrokerScannerTests {
    private typealias F = ScanFixture

    @Test func theScannerSortsWhatItFinds() async throws {
        let f = try F()
        defer { f.cleanUp() }
        // A real process plays the agent a killed broker left behind.
        let orphan = SubprocessTransport(
            TransportSpec(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["600"], environment: [:], workingDirectory: URL(fileURLWithPath: "/")))
        _ = try orphan.start()
        let agent = try #require(await orphan.identity())
        // Whatever this test finds, the process it started does not outlive it.
        defer { kill(agent.pid, SIGKILL) }
        let gone = ProcessIdentity(pid: agent.pid, pgid: agent.pgid, startedAt: agent.startedAt.addingTimeInterval(-3_600))

        let live = try f.makeSession(F.live, agent: FakeBroker.agent, lines: ["a"])
        let broker = try f.serve(F.live)
        let finished = try f.makeSession(F.finished, agent: gone, lines: ["a", "b"], exit: F.exit)
        let orphaned = try f.makeSession(F.orphaned, agent: agent, lines: ["a"])
        let old = try f.makeSession(F.old, lines: ["a"])
        try f.serve(F.old).answerFirst(.unsupported(protocols: [0]))
        try f.makeFolder("junk")
        // A `meta.json` that names another session than its folder.
        try f.makeSession(F.live, in: F.other)

        let found = await f.scanner().scan()
        #expect(found.map(\.kind) == [.live, .dead, .dead, .incompatible, .invalid, .invalid])
        #expect(found.compactMap(\.agentAlive) == [agent])
        #expect(found[0] == .live(sessionId: F.live, meta: live))
        let finishedReplay = try #require(JournalReader.read(directory: f.folder(F.finished), limits: .init()))
        #expect(finishedReplay.records.map(\.line) == [Data("a".utf8), Data("b".utf8)])
        #expect(finishedReplay.exit == F.exit)
        #expect(found[1] == .dead(sessionId: F.finished, meta: finished, replay: finishedReplay, agentAlive: nil))
        #expect(found[2] == .dead(sessionId: F.orphaned, meta: orphaned, replay: JournalReader.read(directory: f.folder(F.orphaned), limits: .init()), agentAlive: agent))
        #expect(found[3] == .incompatible(sessionId: F.old, meta: old))
        #expect(Array(found.suffix(2)) == [.invalid(folder: F.other), .invalid(folder: "junk")])
        // A probe says hello, reads one answer and leaves: it attaches to nothing.
        #expect(broker.hellos == [.hello(protocols: [1], build: FakeBroker.build, afterSeq: nil)])
        #expect(!broker.hasHost)
        // Only folders named like a session were ever probed.
        #expect(f.asked.count == 4)
    }

    @Test func scanningNeverFollowsLinksOutOfTheDataFolder() async throws {
        let f = try F()
        defer { f.cleanUp() }
        // A complete, valid session outside the data folder, and a link to it under a session's name.
        let outside = try ScanFixture()
        defer { outside.cleanUp() }
        try outside.makeSession(F.live, lines: ["secret"])
        try FileManager.default.createSymbolicLink(at: f.folder(F.live), withDestinationURL: outside.folder(F.live))
        // A folder others can enter, and one whose `meta.json` is a link.
        try f.makeSession(F.finished)
        chmod(f.folder(F.finished).path, 0o755)
        try f.makeFolder(F.orphaned)
        try FileManager.default.createSymbolicLink(
            at: f.folder(F.orphaned).appendingPathComponent("meta.json"), withDestinationURL: outside.folder(F.live).appendingPathComponent("meta.json"))
        // Hostile names.
        for name in ["-rf", "..data", "a\u{1B}[2J", "🙂", F.live + "x", F.old.uppercased() + "\u{301}"] { try f.makeFolder(name) }
        try Data().write(to: f.paths.agents.appendingPathComponent("0a0000000000.sock"))
        try Data().write(to: f.paths.agents.appendingPathComponent(".DS_Store"))

        let found = await f.scanner().scan()
        #expect(found.allSatisfy { $0.kind == .invalid })
        #expect(found.count == 8)
        #expect(found.contains(.invalid(folder: F.live)))
        // Nothing was read through a link, and nothing was connected to.
        #expect(f.asked.isEmpty)

        // The folder of all sessions being a link, or open to others, means nothing is scanned.
        let linked = try BrokerRoot()
        defer { linked.cleanUp() }
        try FileManager.default.createSymbolicLink(at: linked.url.appendingPathComponent("agents"), withDestinationURL: outside.paths.agents)
        #expect(await BrokerScanner(paths: BrokerPaths(dataRoot: linked.url), build: FakeBroker.build).scan().isEmpty)
        chmod(outside.paths.agents.path, 0o755)
        #expect(await outside.scanner().scan().isEmpty)
        #expect(await BrokerScanner(paths: BrokerPaths(dataRoot: linked.url.appendingPathComponent("missing")), build: FakeBroker.build).scan().isEmpty)
        // Such a folder says nothing about which sessions have brokers; a missing one does.
        #expect(await BrokerScanner(paths: BrokerPaths(dataRoot: linked.url), build: FakeBroker.build).report().unreadable)
        #expect(await outside.scanner().report().unreadable)
        let missing = await BrokerScanner(paths: BrokerPaths(dataRoot: linked.url.appendingPathComponent("missing")), build: FakeBroker.build).report()
        #expect(missing == BrokerScanReport(entries: [], skipped: 0))
        #expect(!missing.unreadable)
        // A path that cannot be looked at (a file where a folder should be) is not "missing".
        let file = linked.url.appendingPathComponent("plain-file")
        try Data("x".utf8).write(to: file)
        #expect(await BrokerScanner(paths: BrokerPaths(dataRoot: file), build: FakeBroker.build).report().unreadable)
    }

    @Test func aSessionIsOnlyDeadWhenNobodyListensAndNobodyHoldsItsFolder() async throws {
        let f = try F()
        defer { f.cleanUp() }
        // Another host is attached: the broker is there.
        let busy = try f.makeSession(F.live)
        try f.serve(F.live).answerBusy(times: 1)
        // What answers on this socket answers for another session: not this session's broker.
        try f.makeSession(F.finished)
        let stranger = try f.serve(F.live).welcome
        try f.serve(F.finished).setWelcome(stranger)
        try f.serve(F.live).answerBusy(times: 1)
        // It closes without a word: something is there, and nothing is known about it.
        let silent = try f.makeSession(F.orphaned)
        try f.serve(F.orphaned).closeSilently(times: 1)
        // The socket is gone, and a process still holds the folder's lock. Nobody stops it by itself.
        let held = try f.makeSession(F.old)
        let lock = try HostLock.acquire(at: f.folder(F.old).appendingPathComponent(BrokerMain.lockName))
        defer { withExtendedLifetime(lock) {} }
        // Nothing but an empty folder: a broker that died before it wrote anything.
        try f.makeFolder(F.other)

        let found = await f.scanner().scan()
        #expect(found == [
            .live(sessionId: F.live, meta: busy), .invalid(folder: F.finished), .unreachable(sessionId: F.orphaned, meta: silent),
            .unreachable(sessionId: F.old, meta: held), .dead(sessionId: F.other, meta: nil, replay: nil, agentAlive: nil),
        ])
    }

    @Test func whatCannotBeJudgedIsNeverCalledDead() async throws {
        let f = try F()
        defer { f.cleanUp() }
        // Without a `meta.json` nothing can be done with a broker that answers, refuses or holds the folder.
        try f.makeFolder(F.live)
        try f.serve(F.live)
        try f.makeFolder(F.finished)
        try f.serve(F.finished).answerFirst(.unsupported(protocols: [9]))
        try f.makeFolder(F.orphaned)
        // The other end is not this user's, or connecting failed for a reason that says nothing.
        try f.makeSession(F.old)
        try f.failConnect(F.old, with: .rejected)
        let meta = try f.makeSession(F.other)
        try f.failConnect(F.other, with: .failed(errno: EACCES))
        let found = await f.scanner(isLocked: { $0.lastPathComponent == F.orphaned }).scan()
        // Unknown is said as unknown: nothing here is deleted, reaped or stopped on a guess.
        #expect(found == [
            .unreachable(sessionId: F.live, meta: nil), .unreachable(sessionId: F.finished, meta: nil),
            .unreachable(sessionId: F.orphaned, meta: nil), .invalid(folder: F.old), .unreachable(sessionId: F.other, meta: meta),
        ])
    }

    @Test func aBrokerThatWritesItsMetaWhileItIsProbedIsLive() async throws {
        let f = try F()
        defer { f.cleanUp() }
        try f.makeFolder(F.live)
        let broker = try f.serve(F.live)
        let meta = f.meta(F.live, agent: FakeBroker.agent)
        let url = f.folder(F.live).appendingPathComponent("meta.json")
        let scanner = BrokerScanner(
            paths: f.paths,
            connect: { socket async throws(BrokerConnectFailure) in
                // The broker has started meanwhile: its file is there by the time it answers.
                try? meta.write(to: url)
                return try await broker.connect(socket)
            }, build: FakeBroker.build)
        #expect(await scanner.scan() == [.live(sessionId: F.live, meta: meta)])
    }

    @Test func aBrokerThatAcceptsAndSaysNothingIsNotWaitedFor() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let meta = try f.makeSession(F.live)
        let broker = try f.serve(F.live)
        broker.ignoreHellos(times: 1)
        let scanner = f.scanner()
        let scan = Task { await scanner.scan() }
        #expect(await eventually { broker.hellos.count == 1 })
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(4))
        #expect(f.clock.sleepers == 1)
        f.clock.advance(by: .seconds(1))
        // It is there, so it is not dead; and it said nothing, so it is not known to be live.
        #expect(await scan.value == [.unreachable(sessionId: F.live, meta: meta)])
        #expect(await eventually { !broker.hasHost })
    }

    @Test func aScanJudgesABoundedNumberOfEntries() async throws {
        let f = try F()
        defer { f.cleanUp() }
        for index in 0..<(BrokerScanner.maxFolders + 6) { try f.makeFolder(String(format: "entry-%04d", index)) }
        let report = await f.scanner().report()
        // The entries that were left out are counted, and the rest keep the order of their names.
        #expect(report.skipped == 6)
        #expect(report.unjudged == (BrokerScanner.maxFolders..<(BrokerScanner.maxFolders + 6)).map { String(format: "entry-%04d", $0) })
        #expect(!report.unreadable)
        #expect(report.entries == (0..<BrokerScanner.maxFolders).map { .invalid(folder: String(format: "entry-%04d", $0)) })
    }

    // MARK: The system

    @Test func aFolderIsLockedOnlyWhileAProcessHoldsItsLock() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let folder = try f.makeFolder(F.live)
        let file = folder.appendingPathComponent(BrokerMain.lockName)
        #expect(!BrokerScanner.isLocked(folder))
        var lock: HostLock? = try HostLock.acquire(at: file)
        #expect(BrokerScanner.isLocked(folder))
        lock = nil
        #expect(lock == nil)
        // "Eventually": while another test starts a process, the new process holds a copy of
        // every descriptor for a moment, and with it the lock.
        #expect(await eventually { !BrokerScanner.isLocked(folder) })
        // The check takes nothing: a broker can still lock the folder.
        #expect(await eventually { (try? HostLock.acquire(at: file)) != nil })
        // A lock file that cannot be opened is not proof that nobody holds it.
        unlink(file.path)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: folder.appendingPathComponent("elsewhere"))
        #expect(BrokerScanner.isLocked(folder))
    }

    @Test func aProcessIsOnlyTheSameWithItsGroupAndStartTime() {
        let me = AgentBroker.identity(of: getpid())
        #expect(BrokerScanner.isRunning(me))
        #expect(!BrokerScanner.isRunning(ProcessIdentity(pid: me.pid, pgid: me.pgid, startedAt: me.startedAt.addingTimeInterval(-1))))
        #expect(!BrokerScanner.isRunning(ProcessIdentity(pid: me.pid, pgid: me.pgid + 1, startedAt: me.startedAt)))
        // Never the kernel, launchd, a group or nothing at all.
        for pid in [Int32.min, -1, 0, 1] {
            #expect(!BrokerScanner.isRunning(AgentBroker.identity(of: pid)))
        }
        #expect(!BrokerScanner.isRunning(ProcessIdentity(pid: 99_999_999, pgid: 99_999_999, startedAt: Date(timeIntervalSince1970: 0))))
    }
}
