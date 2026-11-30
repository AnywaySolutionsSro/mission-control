import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private let completed = AgentEvent.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false))
private let failed = AgentEvent.turnEnded(TurnEnd(outcome: .failed(.other, "boom"), startedByAgent: false))
private let crashed = AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")

/// I6: sessions outlive the host (spec §6a.2). Each "restart" builds a second `HostEngine`
/// on the same store and brokers; nothing of the first host is cleaned up (a crash).
@Suite(.timeLimit(.minutes(1)))
struct DurabilityEngineTests {
    private func rows(_ range: ClosedRange<Int>) -> [String] { range.map { "row-\($0)" } }

    @Test func aTurnSurvivesAHostRestartWithNothingLostOrDoubled() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let one = try #require(rig.agents.last(of: id))
        one.emit(.turnStarted(id: "t1"))
        for n in 1...80 { one.emit(.row(n)) }
        #expect(await eventually { await rig.timelineIds(id, on: first) == rows(1...80) })
        // The host crashes; the agent works on under its broker and finishes the turn.
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .turnStarted(id: "t1")] + (1...200).map(AgentEvent.row) + [completed]
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await eventually { await rig.timelineIds(id, on: second) == rows(1...200) })
        #expect(await eventually { rig.status(id) == .idle })
        let two = try #require(rig.agents.last(of: id))
        #expect(two.isAttached)
        // One launch in all: the second host attached and restored, it started nothing.
        #expect(rig.brokers.transports.filter { $0.use == .launch }.count == 1)
        #expect(await eventually { two.checkpoints == 1 })
        #expect(rig.killed.all.isEmpty)
    }

    @Test func replayedEventsSendNoPushesAndLiveOnesDo() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let before = rig.poster.posted.count
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .turnStarted(id: "t1"), .row(1), failed, .turnStarted(id: "t2"), .row(2)]
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        let events = StreamRecorder(await second.engine.subscribe(from: nil, remote: false))
        defer { events.cancel() }
        #expect(await eventually { await rig.timelineIds(id, on: second).contains("row-2") })
        #expect(rig.status(id) == .working)
        // After the replay the session behaves as it always does: a failed turn is pushed.
        let two = try #require(rig.agents.last(of: id))
        two.emit(failed)
        #expect(await eventually { rig.poster.posted.count == before + 1 })
        #expect(rig.poster.posted.last?.contains("stopped with an error") == true)
        #expect(events.events.filter { $0.createdDecision != nil }.isEmpty)
    }

    @Test func quittingDetachesAndStopsNothing() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        await first.engine.detachSessions()
        #expect(stub.detaches == 1)
        #expect(stub.stops == 0)
        #expect(rig.brokers.removed.isEmpty)
        // Nothing is started after the quit began.
        let session = try #require(try rig.store.sessions().first)
        await #expect(throws: AgentFailure.refused(HostEngine.stoppingCode)) { _ = try await first.engine.ensureRunning(session) }
    }

    @Test func endingASessionStopsItsBrokerAndRemovesItsJournal() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        _ = await first.engine.handle(.retire(sessionId: id))
        #expect(stub.stops == 1)
        #expect(stub.detaches == 0)
        // The folder goes once its broker no longer holds it (one still held: below).
        #expect(await eventually { rig.brokers.removed == [id] })
    }

    @Test func aFolderIsDeletedOnlyOnceItsBrokerLetsGoOfIt() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.brokers.hold(id)
        // The broker writes its final journal and ends during the third pause.
        rig.brokers.onSleep = { if rig.brokers.sleeps == 3 { rig.brokers.release(id) } }
        try #require(rig.agents.last(of: id)).emit(.exited(crashed))
        #expect(await eventually { rig.brokers.removed == [id] })
        #expect(rig.brokers.sleeps >= 3)
    }

    @Test func aFolderStillHeldAfterTheWaitIsLeftForHousekeeping() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.brokers.hold(id)
        try #require(rig.agents.last(of: id)).emit(.exited(crashed))
        // The wait runs out (5 pauses of 1 ms against a 5 ms limit) with the folder still held.
        #expect(await eventually { rig.brokers.sleeps >= 5 })
        await first.engine.brokerEnded(of: id)
        #expect(rig.brokers.removed.isEmpty)
    }

    @Test func aDeadBrokersJournalIsCollectedAndTheSessionIsInterrupted() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let before = rig.poster.posted.count
        rig.agents.prepare = { stub in stub.replay = [.ready(DurableRig.ready), .turnStarted(id: "t"), .row(1), .exited(crashed)] }
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: DurableRig.agent)]
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        let ids = await rig.timelineIds(id, on: second)
        #expect(ids.first == "row-1")
        #expect(ids.last?.hasPrefix(LiveTimeline.noticePrefix) == true)
        // The agent the broker left was reaped by its identity, and the folder deleted.
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.removed == [id])
        // Its journal's crash is history: nobody is told of it now.
        #expect(rig.poster.posted.count == before)
        // The session resumes under a new broker.
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.brokers.transports.last?.use == .launch)
    }

    @Test func aJournalWithoutAnExitIsCollectedToo() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready), .row(1)]
            stub.endsAfterReplay = true
        }
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: nil)]
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(rig.killed.all.isEmpty)
        #expect(rig.brokers.removed == [id])
        #expect(await rig.timelineIds(id, on: second).last == LiveTimeline.noticePrefix + "1")
    }

    /// A collection whose attach never ends its events holds the start-up only until its
    /// limit, on a clock the test moves. The collection goes on, a launch is refused until it
    /// ends, and its end still interrupts the session.
    @Test func aCollectionThatNeverEndsHoldsTheStartOnlyUntilItsLimit() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready), .row(1)] }
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: nil)]
        let time = VirtualTime()
        let started = Mutex(false)
        let starting = Task {
            let host = try await rig.host(collectWait: { await time.sleep($0, tag: "collect") })
            started.withLock { $0 = true }
            return host
        }
        #expect(await eventually { time.sleeping("collect") == 1 })
        #expect(time.deadlines("collect") == [DurableRig.collectLimit])
        time.advance(DurableRig.collectLimit - .seconds(1))
        #expect(time.sleeping("collect") == 1)
        #expect(!started.withLock { $0 })
        time.advance(.seconds(1))
        // Polled, not awaited: a start that kept waiting fails here instead of hanging.
        try #require(await eventually { started.withLock { $0 } })
        let second = try await starting.value
        #expect(rig.lines.contains("the journal of session \(id) is not read to its end yet"))
        #expect(rig.status(id) != .interrupted)
        // No agent is launched beside the collection still under way.
        let launches = rig.brokers.transports.filter { $0.use == .launch }.count
        let refused = await second.engine.handle(.resumeSession(sessionId: id))
        #expect(refused != [])
        #expect(rig.brokers.transports.filter { $0.use == .launch }.count == launches)
        // The journal ends: the collection finishes as before, and the session resumes.
        try #require(rig.agents.last(of: id)).emit(.exited(crashed))
        #expect(await eventually { rig.status(id) == .interrupted })
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.brokers.transports.last?.use == .launch)
    }

    @Test func aJournalThatCannotBeReadStillEndsTheSessionAndKeepsItsFolder() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { $0.startFailure = .launchFailed("broker") }
        rig.brokers.entries = [.dead(sessionId: id, meta: nil, replay: nil, agentAlive: nil)]
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(rig.lines.contains("reading the journal of session \(id) failed"))
        // What only the journal holds is not deleted unread: the next start reads it first.
        #expect(rig.brokers.removed.isEmpty)
        #expect(await second.engine.isUnreachable(id))
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready)]
            stub.endsAfterReplay = true
        }
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.brokers.removed == [id])
        #expect(rig.brokers.transports.map(\.use).suffix(2) == [.attach, .launch])
    }

    @Test func aLiveBrokerIsNeverReaped() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        // The first host recorded the agent's process; a live broker speaks for it.
        try rig.store.saveProcess(DurableRig.agent, executable: "/usr/bin/node", sessionId: id)
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        _ = try await rig.host()
        #expect(rig.killed.all.isEmpty)
        #expect(rig.brokers.removed.isEmpty)
    }

    @Test func aBrokerWithoutASessionIsStoppedAndRemoved() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let stray = DriveScripts.sessionId(90)
        rig.brokers.entries = [.live(sessionId: stray, meta: FakeBrokers.meta(stray))]
        let host = try await rig.host()
        #expect(rig.brokers.transport(of: stray)?.stops == 1)
        #expect(rig.brokers.removed == [stray])
        #expect(await host.engine.currentScanner().liveSessionIds?.contains(stray) == false)
    }

    @Test func aStrayThatDoesNotStopIsKeptAndKnownToHousekeeping() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let stray = DriveScripts.sessionId(90)
        let other = DriveScripts.sessionId(91)
        rig.brokers.straysHang = true
        rig.brokers.entries = [
            .live(sessionId: stray, meta: FakeBrokers.meta(stray)), .unreachable(sessionId: other, meta: nil),
            .dead(sessionId: DriveScripts.sessionId(92), meta: nil, replay: nil, agentAlive: nil), .invalid(folder: "x"),
        ]
        let host = try await rig.host()
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.lines.contains("was not proven stopped"))
        let live = await host.engine.currentScanner().liveSessionIds ?? []
        #expect(live.isSuperset(of: [stray, other]))
        #expect(!live.contains(DriveScripts.sessionId(92)))
    }

    @Test func afterARebootSessionsAreColdAndResumeLazily() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let working = try await rig.startSession(on: first)
        let idle = try await rig.startSession(on: first)
        try rig.store.upsert(try #require(try rig.store.sessions().first { $0.id == working }).with(status: .working, lastActivity: rig.clock.now))
        let launched = rig.agents.all.count
        _ = try await rig.host(after: .reboot)
        #expect(rig.status(working) == .interrupted)
        #expect(rig.status(idle) == .idle)
        #expect(rig.agents.all.count == launched)
    }

    @Test func checkpointsFollowFinishedTurns() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        stub.emit(.turnStarted(id: "t"))
        stub.emit(completed)
        #expect(await eventually { stub.checkpoints == 1 })
    }

    @Test func aSecondHostCannotStealALiveSession() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { stub in
            stub.startFailure = .launchFailed("broker")
            stub.transportFailure = .busy
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(await rig.timelineIds(id, on: second).last?.hasPrefix(LiveTimeline.noticePrefix) == true)
        // Nothing is launched for it: a resume looks again and finds it still held.
        rig.brokers.entries = [.unreachable(sessionId: id, meta: FakeBrokers.meta(id))]
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
        #expect(rig.brokers.transports.filter { $0.use == .launch }.count == 1)
    }

    @Test func aBrokerThatCannotBeAttachedForAnotherReasonIsLeftAlone() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { stub in
            stub.startFailure = .launchFailed("broker")
            stub.transportFailure = .unreachable
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        _ = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(rig.lines.contains("re-attaching session \(id) failed"))
    }

    @Test func aStartFailureWithoutABrokerFailureIsShownAsNotReattached() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { $0.startFailure = .handshakeFailed("journal has no handshake") }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await rig.timelineIds(id, on: second).last?.hasPrefix(LiveTimeline.noticePrefix) == true)
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
    }

    @Test func anUnreachableBrokerIsShownAndNeverRelaunched() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let pending = try #require(try { () throws -> DecisionRecord in
            let record = DecisionRecord(
                id: UUID(), sessionId: id, requestId: UUID().uuidString, toolName: "Bash", headline: "h", detail: "ls",
                status: .pending, decidedBy: nil, reason: nil, createdAt: rig.clock.now, decidedAt: nil)
            try rig.store.insert(record)
            return record
        }())
        rig.brokers.entries = [.unreachable(sessionId: id, meta: nil)]
        let second = try await rig.host()
        #expect(rig.status(id) == .interrupted)
        #expect(try rig.store.decision(id: pending.id)?.status == .expired)
        let launches = rig.agents.all.count
        // A resume looks again: still unreachable, still nothing started.
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
        #expect(rig.agents.all.count == launches)
        // Once the scan finds nothing, the session may start again.
        rig.brokers.entries = []
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.agents.all.count == launches + 1)
        #expect(await second.engine.currentScanner().liveSessionIds?.contains(id) == true)
    }

    @Test func aLaunchThatTimedOutAdoptsTheBrokerItStarted() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = DriveScripts.sessionId(1)
        rig.agents.prepare = { stub in
            if rig.agents.all.isEmpty {
                stub.startFailure = .launchFailed("broker")
                stub.transportFailure = .launch(.timedOut)
                rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
            }
            stub.replay = [.ready(DurableRig.ready)]
        }
        #expect(try await rig.startSession(on: first) == id)
        #expect(rig.brokers.transports.map(\.use) == [.launch, .attach])
        #expect(await first.engine.liveSessionIds == [id])
    }

    @Test func aLaunchThatFailedForCertainStartsNothingElse() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        rig.agents.prepare = { stub in
            stub.startFailure = .launchFailed("broker")
            stub.transportFailure = .launch(.notInstalled("/nowhere"))
        }
        let reply = await first.engine.handle(.startSession(projectPath: rig.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply != [])
        // The start-up's scan, and the roll-back's look at this one session: no broker runs.
        #expect(rig.brokers.scans == 2)
        #expect(rig.brokers.transports.map(\.use) == [.launch])
    }

    @Test func aLaunchWhoseBrokerIsNotFoundFailsAndOneThatDiedIsCollected() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = DriveScripts.sessionId(1)
        rig.agents.prepare = { stub in
            if rig.agents.all.isEmpty {
                stub.startFailure = .launchFailed("broker")
                stub.transportFailure = .launch(.status(73))
                rig.brokers.entries = [.dead(sessionId: id, meta: nil, replay: nil, agentAlive: nil)]
            }
            stub.endsAfterReplay = true
        }
        let reply = await first.engine.handle(.startSession(projectPath: rig.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply != [])
        // Collected once; the roll-back looks again before it removes the session, and finds it dead.
        #expect(Set(rig.brokers.removed) == [id])
    }

    @Test func aLostBrokerHoldsTheSessionUntilAScanSaysOtherwise() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        stub.lose(.unreachable)
        #expect(await eventually { rig.lines.contains("lost the broker of session \(id)") })
        // Found running at once: it stays held until a start attaches to it.
        #expect(await first.engine.isUnreachable(id))
        rig.brokers.entries = [.unreachable(sessionId: id, meta: nil)]
        #expect(await eventually { rig.status(id) == .interrupted })
        #expect(await eventually { rig.lines.contains("lost the broker of session \(id)") })
        let session = try #require(try rig.store.sessions().first)
        await #expect(throws: AgentFailure.refused(HostEngine.unreachableCode)) { _ = try await first.engine.ensureRunning(session) }
        // Found running again: attached, never launched a second time.
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        _ = try await first.engine.ensureRunning(session)
        #expect(rig.brokers.transports.map(\.use) == [.launch, .attach])
    }

    @Test func aLostBrokerWhoseAgentIsGoneIsCollected() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let stub = try #require(rig.agents.last(of: id))
        rig.agents.prepare = { $0.endsAfterReplay = true }
        rig.brokers.entries = [.dead(sessionId: id, meta: nil, replay: nil, agentAlive: DurableRig.agent)]
        stub.lose(.gone)
        #expect(await eventually { rig.brokers.removed == [id] })
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        // Nothing holds it back any more.
        rig.brokers.entries = []
        #expect(await first.engine.handle(.resumeSession(sessionId: id)) == [])
    }

    @Test func aResumeOfALostSessionWithoutABrokerFolderLaunches() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { $0.endsAfterReplay = true }
        rig.brokers.entries = [.dead(sessionId: id, meta: nil, replay: nil, agentAlive: nil)]
        try #require(rig.agents.last(of: id)).lose(.notListening)
        #expect(await eventually { rig.brokers.removed == [id] })
        rig.brokers.entries = []
        #expect(await first.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(rig.brokers.transports.last?.use == .launch)
    }

    @Test func withoutBrokersTheStartIsTheOldRecovery() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host(brokered: false)
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(DurableRig.agent, executable: "/usr/bin/node", sessionId: id)
        _ = try await rig.host(brokered: false)
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.scans == 0)
    }

    @Test func aCodexPolicyIsKeptAndHandedBackOnTheNextLaunch() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let policy = CodexPolicy(approval: "on-request", sandbox: "readOnly", network: false, collaboration: "default")
        let stub = try #require(rig.agents.last(of: id))
        stub.emit(.policy(policy))
        #expect(await eventually { (try? rig.store.policy(sessionId: id)) != nil })
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        _ = try await rig.host()
        #expect(rig.agents.last(of: id)?.spec.lastAppliedPolicy == policy)
        // Nil forgets it; a stored text that does not read back is no policy.
        let second = try #require(rig.agents.last(of: id))
        second.emit(.policy(nil))
        #expect(await eventually { (try? rig.store.policy(sessionId: id)) == nil })
        try rig.store.setPolicy("not json", sessionId: id)
        let third = try await rig.host()
        #expect(await third.engine.storedPolicy(of: id) == nil)
        try rig.store.rawDatabase.execute("DROP TABLE session_policies")
        second.emit(.policy(policy))
        #expect(await eventually { rig.lines.contains("storing the policy of session \(id) failed") })
    }
    @Test func endingASessionWhoseStopIsNotProvenKeepsIt() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try #require(rig.agents.last(of: id)?.transport).failureValue = .stopTimedOut
        let reply = await first.engine.handle(.retire(sessionId: id))
        #expect(reply == [.error(AgentFailure.refused(HostEngine.notStoppedCode).message)])
        #expect(rig.status(id) == .interrupted)
        #expect(rig.brokers.removed.isEmpty)
        #expect(await first.engine.isUnreachable(id))
    }

    @Test func endingAColdSessionStopsTheBrokerAnEarlierRunLeft() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        // A later host that did not attach it (it was cold then) finds its broker at the end.
        let second = try await rig.host()
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        #expect(rig.brokers.transport(of: id)?.stops == 1)
        #expect(rig.brokers.removed == [id])
        #expect(rig.status(id) == nil)
    }

    @Test func aColdSessionWhoseBrokerCannotBeStoppedIsKept() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let other = try await rig.startSession(on: first)
        let third = try await rig.startSession(on: first)
        let second = try await rig.host()
        rig.brokers.straysHang = true
        rig.brokers.entries = [
            .live(sessionId: id, meta: FakeBrokers.meta(id)), .unreachable(sessionId: other, meta: nil),
            .dead(sessionId: third, meta: nil, replay: nil, agentAlive: DurableRig.agent),
        ]
        #expect(await second.engine.handle(.retire(sessionId: id)) != [])
        #expect(await second.engine.handle(.retire(sessionId: other)) != [])
        #expect(rig.status(id) == .interrupted)
        #expect(rig.status(other) == .interrupted)
        // A dead broker's agent that outlives its kill keeps its session too.
        rig.survivesKill.set()
        #expect(await second.engine.handle(.retire(sessionId: third)) != [])
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.removed.isEmpty)
        // Once its broker is found gone, ending it works with no Resume first; one whose
        // broker died is collected on the way.
        rig.brokers.entries = [.dead(sessionId: id, meta: nil, replay: nil, agentAlive: nil)]
        rig.agents.prepare = { $0.endsAfterReplay = true }
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        rig.brokers.entries = []
        #expect(await second.engine.handle(.retire(sessionId: other)) == [])
        #expect(rig.status(id) == nil)
        #expect(rig.status(other) == nil)
    }

    @Test func aDeadBrokersAgentThatOutlivesItsKillKeepsItsSessionAndFolder() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.survivesKill.set()
        rig.brokers.entries = [.dead(sessionId: id, meta: FakeBrokers.meta(id), replay: nil, agentAlive: DurableRig.agent)]
        let second = try await rig.host()
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.status(id) == .interrupted)
        #expect(await second.engine.isUnreachable(id))
        #expect(rig.lines.contains("still runs"))
    }

    @Test func aDeadBrokerWithoutASessionHasItsAgentReaped() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let gone = DriveScripts.sessionId(80)
        rig.brokers.entries = [.dead(sessionId: gone, meta: nil, replay: nil, agentAlive: DurableRig.agent)]
        let host = try await rig.host()
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(await host.engine.currentScanner().liveSessionIds?.contains(gone) == false)
        // One whose agent outlives the kill is kept from housekeeping.
        rig.survivesKill.set()
        let again = try await rig.host()
        #expect(await again.engine.currentScanner().liveSessionIds?.contains(gone) == true)
    }
    @Test func aRestoreThatDoesNotSettleInTimeDoesNotHoldTheStart() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready)]
            stub.openRequestsDelay = .seconds(5)
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let started = ContinuousClock.now
        _ = try await rig.host(settleLimit: .milliseconds(20))
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(rig.lines.contains("is not settled yet"))
    }

    @Test func aReplayedSignInStateIsHistory() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready), .notice(.authRequired)] }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await second.engine.lifecycleRuntime.needsLogin.isEmpty)
        // Live, the same notice flags the agent.
        try #require(rig.agents.last(of: id)).emit(.notice(.authRequired))
        #expect(await eventually { await second.engine.lifecycleRuntime.needsLogin.contains(id) })
    }

    @Test func housekeepingDoesNotRunBesideTheStartUpCollection() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let ticked = RigFlag()
        rig.agents.prepare = { stub in
            stub.replay = [.ready(DurableRig.ready)]
            stub.openRequestsDelay = .seconds(2)
            // While the start-up settles this restore, a housekeeping tick comes.
            stub.onOpenRequests = {
                Task {
                    guard let engine = rig.latest.withLock({ $0 }) else { return }
                    await engine.useHousekeeping(
                        probe: LoadProbe(loadPerCore: { 0.1 }, thermalIsCalm: { true }), volume: { _ in (1_000_000, 900_000) })
                    await engine.configureHousekeeping(home: rig.base.path)
                    rig.clock.advance(by: 86_400)
                    await engine.housekeepIfDue()
                    ticked.set()
                }
            }
        }
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        let second = try await rig.host()
        #expect(await eventually { ticked.value })
        // It did not run beside the start-up: no report, nothing running.
        #expect(await second.engine.lastReport() == nil)
        // The next tick, after the start, runs it.
        rig.clock.advance(by: 86_400)
        await second.engine.housekeepIfDue()
        await second.engine.housekeepingRunEnded()
        #expect(await second.engine.lastReport() != nil)
    }
    @Test func aLaunchWhoseBrokerCannotBeReachedKeepsItsSessionAndSaysSo() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = DriveScripts.sessionId(1)
        rig.agents.prepare = { stub in
            stub.startFailure = .launchFailed("broker")
            stub.transportFailure = .launch(.timedOut)
            rig.brokers.entries = [.unreachable(sessionId: id, meta: nil)]
        }
        let reply = await first.engine.handle(.startSession(projectPath: rig.project, prompt: nil, permissionMode: .rules, agent: .claude))
        #expect(reply != [])
        // Its agent may run: the session stays, unreachable, and says why.
        #expect(rig.status(id) == .interrupted)
        #expect(await first.engine.isUnreachable(id))
        #expect(await rig.timelineIds(id, on: first).last?.hasPrefix(LiveTimeline.noticePrefix) == true)
    }
}

/// I6 with I4: the hand-off counts an agent that runs under a broker no driver holds.
@Suite(.timeLimit(.minutes(1)))
struct DurableHandoffTests {
    @Test func aColdSessionWhoseBrokerStillRunsHasAnAgent() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = DriveScripts.sessionId(7)
        #expect(await !host.engine.hasBrokeredAgent(id))
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        #expect(await host.engine.hasBrokeredAgent(id))
        rig.brokers.entries = [.unreachable(sessionId: id, meta: nil)]
        #expect(await host.engine.hasBrokeredAgent(id))
        // Unreachable already: no scan is needed to say so.
        let scans = rig.brokers.scans
        #expect(await host.engine.hasBrokeredAgent(id))
        #expect(rig.brokers.scans == scans)
        let direct = try await rig.host(brokered: false)
        #expect(await !direct.engine.hasBrokeredAgent(id))
    }

    @Test func aDeadBrokerFoundBeforeAHandOffIsCollectedFirst() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        _ = await host.engine.handle(.retire(sessionId: id))
        let other = try await rig.startSession(on: host)
        await host.engine.brokerEnded(of: other)
        rig.agents.prepare = { $0.endsAfterReplay = true }
        rig.brokers.entries = [.dead(sessionId: other, meta: nil, replay: nil, agentAlive: DurableRig.agent)]
        try #require(rig.agents.last(of: other)).lose(.gone)
        #expect(await eventually { rig.brokers.removed.contains(other) })
        rig.brokers.entries = [.dead(sessionId: other, meta: nil, replay: nil, agentAlive: nil)]
        #expect(await !host.engine.hasBrokeredAgent(other))
    }
}

/// I6 with I4: the window of a hand-off opens only after the stopped agent's broker has
/// written its final journal and ended.
@Suite(.timeLimit(.minutes(1)))
struct BrokerHandoffOrderTests {
    @Test func openInTerminalWaitsForTheBrokersFinalJournal() async throws {
        let held = Mutex(true)
        let order = Mutex<OrderLog?>(nil)
        let brokers = BrokerRuntime(
            transport: { id, _, use, _ in FakeDurable(sessionId: id, use: use) },
            scan: { BrokerScanReport(entries: [], skipped: 0) }, scanSession: { _ in nil }, terminate: { _ in false },
            isHeld: { _ in
                held.withLock { $0 }
            },
            removeFolder: { _ in true },
            sleep: { _ in
                // The broker journals the exit, writes `final` and ends during the wait.
                let log = order.withLock { $0 }
                held.withLock { still in
                    if still { log?.note("broker.final") }
                    still = false
                }
                await Task.yield()
            },
            drainLimit: .seconds(5), drainPoll: .milliseconds(1))
        let t = try await HandoffHarness(brokers: brokers)
        defer { t.h.cleanup() }
        order.withLock { $0 = t.order }
        let session = try await t.started()
        #expect(await t.open(session.id) == [])
        #expect(t.steps == ["driver.stop", "driver.exited", "broker.final", "tmux.new-session"])
    }
}
