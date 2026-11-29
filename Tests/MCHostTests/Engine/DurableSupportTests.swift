import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// I6's small parts: the store's links and policies, the live broker runtime's checks, and
/// the reaping of an agent a dead broker left.
@Suite struct DurableSupportTests {
    private let decision = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    private func record(_ id: UUID, session: String, at seconds: Double) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: session, requestId: id.uuidString, toolName: "Bash", headline: "h", detail: "ls", status: .pending,
            decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: seconds), decidedAt: nil)
    }

    // MARK: Store

    @Test func linksAreKeptByDecisionNewestFirstAndPrunedWithTheirDecisions() throws {
        let store = try Store(path: ":memory:")
        let later = UUID()
        try store.insert(record(decision, session: "s", at: 1))
        try store.insert(record(later, session: "s", at: 2))
        try store.saveRequestLink(DecisionRequestLink(decisionId: decision, agentRequestId: "r1", digest: nil), sessionId: "s")
        try store.saveRequestLink(DecisionRequestLink(decisionId: later, agentRequestId: "r1", digest: "d"), sessionId: "s")
        // A link saved again replaces the one before.
        try store.saveRequestLink(DecisionRequestLink(decisionId: later, agentRequestId: "r2", digest: "d2"), sessionId: "s")
        #expect(try store.requestLinks(sessionId: "s") == [
            DecisionRequestLink(decisionId: later, agentRequestId: "r2", digest: "d2"),
            DecisionRequestLink(decisionId: decision, agentRequestId: "r1", digest: nil),
        ])
        #expect(try store.requestLinks(sessionId: "other").isEmpty)
        // A link whose decision is gone is forgotten by a prune; one that is not a UUID is not read.
        let triggers = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'decisions'") { try $0.text(0) }
        for trigger in triggers { try store.rawDatabase.execute("DROP TRIGGER \(trigger)") }
        try store.rawDatabase.execute("DELETE FROM decisions WHERE id = ?", [.text(decision.uuidString)])
        try store.pruneRequestLinks()
        #expect(try store.requestLinks(sessionId: "s").map(\.decisionId) == [later])
        try store.rawDatabase.execute("UPDATE decision_requests SET decision_id = 'not-a-uuid'")
        try store.rawDatabase.execute("UPDATE decisions SET id = 'not-a-uuid'")
        #expect(try store.requestLinks(sessionId: "s").isEmpty)
    }

    @Test func aPolicyIsKeptUntilItIsForgottenOrTooLong() throws {
        let store = try Store(path: ":memory:")
        #expect(try store.policy(sessionId: "s") == nil)
        try store.setPolicy("{\"a\":1}", sessionId: "s")
        try store.setPolicy("{\"a\":2}", sessionId: "s")
        #expect(try store.policy(sessionId: "s") == "{\"a\":2}")
        try store.setPolicy(String(repeating: "x", count: Store.maxPolicyBytes + 1), sessionId: "s")
        #expect(try store.policy(sessionId: "s") == nil)
        try store.setPolicy("p", sessionId: "s")
        try store.setPolicy(nil, sessionId: "s")
        #expect(try store.policy(sessionId: "s") == nil)
    }

    // MARK: The live broker runtime

    @Test func theLiveRuntimeSignalsOnlyTheProcessItWasToldOf() {
        var sent: [(Int32, Int32)] = []
        let me = ProcessIdentity(pid: 4_400_000, pgid: 4_400_000, startedAt: Date(timeIntervalSince1970: 1))
        #expect(!BrokerRuntime.terminate(me, isRunning: { _ in false }, signal: { sent.append(($0, $1)); return 0 }))
        #expect(BrokerRuntime.terminate(me, isRunning: { _ in true }, signal: { sent.append(($0, $1)); return 0 }))
        #expect(!BrokerRuntime.terminate(me, isRunning: { _ in true }, signal: { _, _ in -1 }))
        let launchd = ProcessIdentity(pid: 1, pgid: 1, startedAt: Date(timeIntervalSince1970: 1))
        #expect(!BrokerRuntime.terminate(launchd, isRunning: { _ in true }, signal: { sent.append(($0, $1)); return 0 }))
        #expect(sent.map(\.0) == [4_400_000])
        #expect(sent.map(\.1) == [SIGTERM])
    }

    @Test func theLiveRuntimeDeletesOnlyAPrivateSessionFolder() async throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let paths = BrokerPaths(dataRoot: root.url)
        let id = FakeBroker.sessionId
        let runtime = BrokerRuntime.live(dataRoot: root.url, build: "1.0", keepAwake: false)
        #expect(!runtime.removeFolder("../escape"))
        #expect(!runtime.removeFolder(id))
        try FileManager.default.createDirectory(at: paths.agents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let folder = try paths.folder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        #expect(!runtime.removeFolder(id))
        chmod(folder.path, 0o700)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("meta.json"))
        #expect(!runtime.isHeld(id))
        #expect(!runtime.isHeld("no-uuid"))
        #expect(runtime.removeFolder(id))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        // A folder that cannot be removed: its parent may not be written.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: folder.appendingPathComponent("x"))
        chmod(folder.path, 0o500)
        defer { chmod(folder.path, 0o700) }
        #expect(!BrokerRuntime.removeFolder(of: id, in: paths))
        #expect(!runtime.terminate(ProcessIdentity(pid: 4_400_001, pgid: 4_400_001, startedAt: Date(timeIntervalSince1970: 1))))
        #expect(await runtime.scan().entries.count == 1)
        await runtime.sleep(.zero)
    }

    @Test func theLiveRuntimeMakesLaunchesAndAttachesOverBrokerTransports() {
        let root = URL(fileURLWithPath: "/nonexistent-octopod-root")
        let runtime = BrokerRuntime.live(dataRoot: root, build: "1.0", keepAwake: true)
        let spec = TransportSpec(executable: URL(fileURLWithPath: "/bin/false"), arguments: [], environment: [:], workingDirectory: root)
        #expect(runtime.transport(FakeBroker.sessionId, .claude, .launch, spec) is BrokerTransport)
        #expect(runtime.transport(FakeBroker.sessionId, .codex, .attach, spec) is BrokerTransport)
        #expect(BrokerRuntime.ephemeralPrefixes(of: .claude) == ClaudeLaunch.ephemeralPrefixes)
        #expect(BrokerRuntime.ephemeralPrefixes(of: .codex) == CodexLaunch.ephemeralPrefixes)
        #expect(BrokerRuntime.ephemeralPrefixes(of: .unknown).isEmpty)
        #expect(AgentRuntime.brokered(dataRoot: root, build: "1.0", keepAwake: false, log: { _ in }).broker != nil)
    }

    // MARK: Reaping

    @Test func anAgentADeadBrokerLeftIsKilledOnlyWhileItIsStillThatProcess() {
        let started = Date(timeIntervalSince1970: 1_800_000_000.25)
        let agent = ProcessIdentity(pid: 4_500_000, pgid: 4_500_000, startedAt: started)
        let killed = KillLog()
        let probe = OrphanReaper.Probe(
            startTime: { $0 == agent.pid ? started : nil }, executable: { _ in nil }, pgid: { $0 },
            killGroup: { killed.add($0, $1) })
        let reused = ProcessIdentity(pid: 4_500_000, pgid: 4_500_000, startedAt: Date(timeIntervalSince1970: 1))
        let member = ProcessIdentity(pid: 4_500_000, pgid: 4_400_000, startedAt: started)
        let gone = OrphanReaper.reapAgents([("a", agent), ("b", reused), ("c", member)], probe: probe, log: { _ in })
        #expect(gone == ["a"])
        #expect(killed.all == ["4500000:\(SIGKILL)"])
        // The recorded-process check still compares the program as well.
        #expect(!OrphanReaper.matches(agent, executable: "", probe: probe))
        #expect(!OrphanReaper.matches(agent, executable: "/bin/x", probe: probe))
    }
}
