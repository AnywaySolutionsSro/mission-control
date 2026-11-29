import Darwin
import Foundation
import Testing
@testable import MCHost

extension AgentBroker {
    var lastSeq: Int64 { journal.lastSeq }
    var isAttached: Bool { host != nil }
    var hasExit: Bool { journal.exit != nil }
}

extension BrokerFixture {
    static let canUseTool = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool"}}"#
    static let answerText = #"{"type":"control_response","response":{"request_id":"r1"}}"#
    static let answer = Data(answerText.utf8)

    func journaled(_ seq: Int64) async -> Bool {
        await eventually { await self.broker.lastSeq == seq }
    }

    /// Lets the agent end and waits for the broker.
    func shutDown() async {
        agent.exit(0)
        _ = await runResult
        cleanUp()
    }
}

/// The agent's output: journal before deliver, no host, back-pressure and the exit.
@Suite struct AgentBrokerTests {
    @Test func outputIsJournaledBeforeItIsDelivered() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.emit("a")
        b.agent.emit("b")
        #expect(await host.next(2) == [.record(b.rec(1, .agentToHost, "a")), .record(b.rec(2, .agentToHost, "b"))])
        // The journal had made each record's append before the host was sent the record.
        #expect(host.appendsAtRecord.map(\.seq) == [1, 2])
        #expect(host.appendsAtRecord.allSatisfy { Int64($0.appends) >= $0.seq })
        #expect(await b.broker.isReadingAgent)
        await b.shutDown()
    }

    @Test func withNoHostTheAgentKeepsRunningAndAnApprovalWaits() async throws {
        let b = try BrokerFixture()
        b.agent.emit(BrokerFixture.canUseTool)
        b.clock.advance(by: .seconds(3_600))
        #expect(await b.journaled(1))
        // Nothing was answered for the user, and nothing stopped the agent.
        #expect(await b.broker.result == nil)
        #expect(await b.broker.isReadingAgent)
        #expect(b.agent.stdin.isEmpty)
        #expect(b.agent.stopCalls == 0)
        let (host, welcome) = try await b.attachHost(afterSeq: nil)
        #expect(welcome == BrokerWelcome(
            protocol: 1, build: BrokerFixture.build, sessionId: BrokerFixture.sessionId, agent: ScriptedAgent.identity,
            firstSeq: 1, lastSeq: 1, agentRunning: true))
        #expect(await host.next(1) == [.record(b.rec(1, .agentToHost, BrokerFixture.canUseTool))])
        await b.shutDown()
    }

    @Test func reattachingAfterNReplaysTheRestOnceAndThenGoesLive() async throws {
        let b = try BrokerFixture()
        let (first, _) = try await b.attachHost(afterSeq: nil)
        for line in ["a", "b", "c"] { b.agent.emit(line) }
        _ = await first.next(3)
        await b.broker.detach(first.peer)
        b.agent.emit("d")
        #expect(await b.journaled(4))
        let (second, welcome) = try await b.attachHost(afterSeq: 3, pid: 101)
        #expect(welcome.lastSeq == 4)
        #expect(await second.next(1) == [.record(b.rec(4, .agentToHost, "d"))])
        b.agent.emit("e")
        #expect(await second.next(1) == [.record(b.rec(5, .agentToHost, "e"))])
        // Welcome, d and e: nothing twice. The host that left got nothing more.
        #expect(second.all.count == 3)
        #expect(first.all.count == 4)
        await b.shutDown()
    }

    @Test func noRecordFallsBetweenTheReplayAndTheLiveStream() async throws {
        let b = try BrokerFixture()
        let agent = b.agent
        let writer = Task {
            for index in 1...300 {
                agent.emit("line \(index)")
                if index.isMultiple(of: 5) { try? await Task.sleep(for: .microseconds(300)) }
            }
        }
        var seen: [Int64] = []
        var round: Int32 = 0
        while seen.count < 300, round < 20_000 {
            round += 1
            let (host, _) = try await b.attachHost(afterSeq: seen.last, pid: 500 + round)
            try? await Task.sleep(for: .microseconds(200))
            await b.broker.detach(host.peer)
            seen += host.all.compactMap { message in
                guard case .record(let record) = message else { return nil }
                return record.seq
            }
        }
        await writer.value
        // Each host took up after the last record the one before it had: every number once, in order.
        #expect(seen == Array(1...300))
        await b.shutDown()
    }

    @Test func aHostAheadOfTheJournalGetsEverything() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        b.agent.emit("b")
        #expect(await b.journaled(2))
        // Its number is from another journal: this is a fresh start, not "up to date".
        let (ahead, welcome) = try await b.attachHost(afterSeq: 9)
        #expect(welcome.lastSeq == 2)
        #expect(await ahead.next(2) == [.record(b.rec(1, .agentToHost, "a")), .record(b.rec(2, .agentToHost, "b"))])
        await b.broker.detach(ahead.peer)
        let (current, _) = try await b.attachHost(afterSeq: 2, pid: 101)
        #expect(current.all.count == 1)
        await b.shutDown()
    }

    @Test func gapsAreToldInTheirPlaceAmongTheRecords() async throws {
        // Each 100-byte line fills a segment of its own.
        let b = try BrokerFixture(limits: JournalLimits(segmentBytes: 256))
        let line = String(repeating: "x", count: 100)
        let (host, _) = try await b.attachHost(afterSeq: nil)
        for _ in 1...5 { b.agent.emit(line) }
        _ = await host.next(5)
        #expect(await b.send(.pin(seq: 1), from: host) == [])
        #expect(await b.send(.checkpoint(seq: 3), from: host) == [])
        await b.broker.detach(host.peer)

        let (all, welcome) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(welcome.firstSeq == 1)
        #expect(await all.next(4) == [
            .record(b.rec(1, .agentToHost, line)), .gap(from: 2, to: 3), .record(b.rec(4, .agentToHost, line)),
            .record(b.rec(5, .agentToHost, line)),
        ])
        #expect(await b.send(.checkpoint(seq: 5), from: all) == [])
        await b.broker.detach(all.peer)

        // Everything after the pinned handshake is gone: the gap comes last.
        let (late, _) = try await b.attachHost(afterSeq: nil, pid: 102)
        #expect(await late.next(2) == [.record(b.rec(1, .agentToHost, line)), .gap(from: 2, to: 5)])
        await b.shutDown()
    }

    @Test func aDamagedJournalIsNeverServed() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        b.agent.emit("b")
        #expect(await b.journaled(2))
        let segment = try #require(try FileManager.default.contentsOfDirectory(atPath: b.folder.path).first { $0.hasPrefix("journal-") })
        try Data("not a record\n".utf8).write(to: b.folder.appendingPathComponent(segment))

        let (host, welcome) = try await b.attachHost(afterSeq: nil)
        #expect(welcome.lastSeq == 2)
        #expect(await host.next(1) == [.gap(from: 1, to: 2)])
        // What is journaled from now on is still delivered.
        b.agent.emit("c")
        #expect(await host.next(1) == [.record(b.rec(3, .agentToHost, "c"))])
        b.agent.exit(0)
        #expect(await host.next(1).first?.isExit == true)
        await b.broker.detach(host.peer)

        // The exit has a number of its own, which is never part of a gap.
        let (late, _) = try await b.attachHost(afterSeq: nil, pid: 101)
        #expect(await late.next(2).map(\.isExit) == [false, true])
        #expect(late.all.contains(.gap(from: 1, to: 3)))
        await b.broker.detach(late.peer)
        let (current, _) = try await b.attachHost(afterSeq: 3, pid: 102)
        #expect(await current.next(1).first?.isExit == true)
        #expect(current.all.count == 2)
        await b.shutDown()
    }

    @Test func aFullDiskPausesTheAgentInsteadOfLosingOutput() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.files.faulty.failAppends(with: ENOSPC)
        b.agent.emit("x")
        b.agent.emit("y")
        #expect(await host.next(1) == [.degraded(reason: .diskFull)])
        #expect(await b.broker.isReadingAgent == false)
        // It tries again, says nothing twice and does not ask the agent for its next line.
        #expect(await b.clock.waitForSleepers())
        b.clock.advance(by: .seconds(1))
        #expect(await b.clock.waitForSleepers())
        #expect(b.agent.pulls == 1)
        #expect(host.unreadCount == 0)
        #expect(await b.broker.lastSeq == 0)

        b.files.faulty.failAppends(with: nil)
        b.clock.advance(by: .seconds(1))
        #expect(await host.next(3) == [.recovered, .record(b.rec(1, .agentToHost, "x")), .record(b.rec(2, .agentToHost, "y"))])
        #expect(await b.broker.isReadingAgent)
        await b.shutDown()
    }

    @Test func aFullJournalIsReportedAndACheckpointFreesIt() async throws {
        let b = try BrokerFixture(limits: JournalLimits(segmentBytes: 256, essentialBytes: 512))
        let line = String(repeating: "x", count: 100)
        let (host, _) = try await b.attachHost(afterSeq: nil)
        for _ in 1...3 { b.agent.emit(line) }
        #expect(await host.next(3) == [
            .record(b.rec(1, .agentToHost, line)), .record(b.rec(2, .agentToHost, line)), .degraded(reason: .journalFull),
        ])
        // The host's own line still gets through: an answer or an interrupt has a reserve.
        let id = UUID()
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: host) == [.written(id: id, seq: 3)])
        // The host checkpoints at once, to the last record it has applied.
        #expect(await b.send(.checkpoint(seq: 2), from: host) == [])
        #expect(await b.clock.waitForSleepers())
        b.clock.advance(by: .seconds(1))
        #expect(await host.next(2) == [.recovered, .record(b.rec(4, .agentToHost, line))])
        await b.shutDown()
    }

    @Test func aJournalThatFailsForAnotherReasonIsReportedToEveryHostThatAttaches() async throws {
        let b = try BrokerFixture()
        let (first, _) = try await b.attachHost(afterSeq: nil)
        b.files.faulty.failAppends(with: EIO)
        b.agent.emit("x")
        #expect(await first.next(1) == [.degraded(reason: .unknown)])
        await b.broker.detach(first.peer)
        let (second, _) = try await b.attachHost(afterSeq: 0, pid: 101)
        #expect(await second.next(1) == [.degraded(reason: .unknown)])

        // A broker whose task is cancelled gives up, and never calls the journal final.
        #expect(await b.clock.waitForSleepers())
        b.running?.cancel()
        #expect(await b.runResult == BrokerStatus.journalFailed)
        #expect(b.meta?.final == false)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit == nil)
        b.cleanUp()
    }

    @Test func aSlowHostHoldsTheAgentBackAndAHostThatLeavesDoesNot() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        #expect(await eventually { b.agent.pulls == 1 })
        host.setCongested(true)
        b.agent.emit("a")
        b.agent.emit("b")
        #expect(await host.next(1) == [.record(b.rec(1, .agentToHost, "a"))])
        #expect(await eventually { host.drainWaiters == 1 })
        #expect(await b.broker.isReadingAgent == false)
        #expect(b.agent.pulls == 1)
        host.setCongested(false)
        #expect(await host.next(1) == [.record(b.rec(2, .agentToHost, "b"))])
        #expect(await eventually { await b.broker.isReadingAgent })

        host.setCongested(true)
        b.agent.emit("c")
        b.agent.emit("d")
        #expect(await host.next(1) == [.record(b.rec(3, .agentToHost, "c"))])
        #expect(await eventually { host.drainWaiters == 1 })
        await b.broker.detach(host.peer)
        host.close()
        #expect(await b.journaled(4))
        await b.shutDown()
    }

    @Test func linesThatNoRecordCanHoldAreDropped() async throws {
        let b = try BrokerFixture(limits: JournalLimits(maxLineBytes: 16))
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.emit(.oversizedLine(bytes: 9 << 20))
        b.agent.emit(String(repeating: "x", count: 17))
        b.agent.emit("ok")
        // Each line that was too long has its own number: the host learns that it was there.
        #expect(await host.next(3) == [
            .dropped(JournalDrop(seq: 1, bytes: 9 << 20)), .dropped(JournalDrop(seq: 2, bytes: 17)), .record(b.rec(3, .agentToHost, "ok")),
        ])
        #expect(await b.broker.isReadingAgent)
        // A host that attaches later finds them in their place, and they are no gaps.
        await b.broker.detach(host.peer)
        let (later, _) = try await b.attachHost(afterSeq: 1, pid: 101)
        #expect(await later.next(2) == [.dropped(JournalDrop(seq: 2, bytes: 17)), .record(b.rec(3, .agentToHost, "ok"))])
        let read = try #require(JournalReader.read(directory: b.folder, limits: JournalLimits(maxLineBytes: 16)))
        #expect(read.drops == [JournalDrop(seq: 1, bytes: 9 << 20), JournalDrop(seq: 2, bytes: 17)])
        #expect(read.gaps.isEmpty)
        #expect(read.records.map(\.seq) == [3])
        let id = UUID()
        #expect(await b.send(.write(id: id, line: Data(repeating: 120, count: 17)), from: later) == [.refused(id: id, reason: "line too large")])
        await b.shutDown()
    }

    @Test func whenTheAgentExitsTheJournalIsFinalAndTheBrokerLeaves() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        b.agent.emit("a")
        b.agent.emit("b")
        _ = await host.next(2)
        #expect(b.meta?.final == false)
        #expect(b.meta?.agent == ScriptedAgent.identity)
        b.agent.exit(0)
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        #expect(await host.next(1) == [.exited(exit, seq: 3)])
        #expect(await b.runResult == BrokerStatus.ok)
        let meta = try #require(b.meta)
        #expect(meta.final)
        #expect(meta.build == BrokerFixture.build)
        #expect(meta.broker.pid == getpid())
        #expect(meta.agentExecutable == "/usr/local/bin/agent")
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit == exit)
        #expect(await b.broker.isReadingAgent == false)

        // A host that comes late learns that it is over, and can write nothing more.
        await b.broker.detach(host.peer)
        let (late, welcome) = try await b.attachHost(afterSeq: 2, pid: 101)
        #expect(!welcome.agentRunning)
        #expect(welcome.agent == nil)
        #expect(welcome.lastSeq == 3)
        #expect(await late.next(1) == [.exited(exit, seq: 3)])
        let id = UUID()
        #expect(await b.send(.write(id: id, line: BrokerFixture.answer), from: late) == [.refused(id: id, reason: "agent exited")])
        b.cleanUp()
    }

    @Test func anAgentThatCannotStartLeavesAJournalThatSaysSo() async throws {
        let agent = ScriptedAgent()
        agent.failStart(with: .notExecutable("/usr/local/bin/agent"))
        let b = try BrokerFixture(agent: agent)
        #expect(await b.runResult == BrokerStatus.agentFailed)
        #expect(b.meta?.final == true)
        #expect(b.meta?.agent == nil)
        let (host, welcome) = try await b.attachHost(afterSeq: nil)
        #expect(!welcome.agentRunning)
        let exit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "octopod-agentd could not start the agent")
        #expect(await host.next(1) == [.exited(exit, seq: 1)])
        b.cleanUp()
    }

    @Test func aConnectionWaitsUntilTheAgentHasStartedOrFailedTo() async throws {
        for fails in [false, true] {
            let agent = ScriptedAgent()
            if fails { agent.failStart(with: .spawnFailed(errno: EAGAIN)) }
            let b = try BrokerFixture(agent: agent, runs: false)
            let expected = fails ? BrokerStatus.agentFailed : BrokerStatus.ok
            let waiting = Task { await b.broker.ready() }
            try await Task.sleep(for: .milliseconds(20))
            #expect(agent.startCalls == 0)
            let running = Task { await b.broker.run() }
            #expect(await waiting.value == expected)
            #expect(agent.startCalls == 1)
            // From then on nobody waits.
            #expect(await b.broker.ready() == expected)
            let (_, welcome) = try await b.attachHost(afterSeq: nil)
            #expect(welcome.agent == (fails ? nil : ScriptedAgent.identity))
            agent.exit(0)
            #expect(await running.value == (fails ? BrokerStatus.agentFailed : BrokerStatus.ok))
            b.cleanUp()
        }
    }

    @Test func aStreamThatEndsWithoutAnExitIsACrash() async throws {
        let b = try BrokerFixture()
        b.agent.emit("a")
        b.agent.end()
        #expect(await b.runResult == BrokerStatus.ok)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit == AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: ""))
        b.cleanUp()
    }

    @Test func sigtermStopsTheAgentGroupGracefully() async throws {
        let b = try BrokerFixture()
        await b.broker.terminate()
        #expect(b.agent.stops == [.seconds(5)])
        #expect(await b.runResult == BrokerStatus.ok)
        #expect(JournalReader.read(directory: b.folder, limits: .init())?.exit?.reason == .requested)
        #expect(b.meta?.final == true)
        b.cleanUp()
    }

    @Test func aSessionIdThatNamesNoFolderStartsNoAgent() async throws {
        let b = try BrokerFixture(sessionId: "../x")
        // No host could find the agent again: it is not started.
        #expect(await b.runResult == BrokerStatus.unusable)
        #expect(b.agent.startCalls == 0)
        #expect(await b.broker.ready() == BrokerStatus.unusable)
        #expect(BrokerLog(sessionId: "../x").session == "-")
        #expect(!FileManager.default.fileExists(atPath: b.metaURL.path))
        #expect(!FileManager.default.fileExists(atPath: b.root.url.appendingPathComponent("x").path))
        b.cleanUp()
    }

    @Test func aProcessIsNamedByItsPidGroupAndStart() {
        let own = AgentBroker.identity(of: getpid())
        #expect(own.pid == getpid())
        #expect(own.pgid == getpgrp())
        #expect(own.startedAt > Date(timeIntervalSince1970: 1_000_000_000))
        #expect(AgentBroker.identity(of: getpid(), startTime: { _ in nil }).startedAt == Date(timeIntervalSince1970: 0))
    }

    @Test func failuresMapToWhatTheHostIsTold() {
        #expect(AgentBroker.degradation(.full) == .journalFull)
        #expect(AgentBroker.degradation(.io(errno: ENOSPC)) == .diskFull)
        #expect(AgentBroker.degradation(.io(errno: EDQUOT)) == .diskFull)
        #expect(AgentBroker.degradation(.io(errno: EIO)) == .unknown)
        #expect(AgentBroker.degradation(.finished) == .unknown)
        #expect(BrokerRefusal.reason(.full) == "journal full")
        #expect(BrokerRefusal.reason(.io(errno: ENOSPC)) == "disk full")
        #expect(BrokerRefusal.reason(.io(errno: EDQUOT)) == "disk full")
        #expect(BrokerRefusal.reason(.io(errno: EIO)) == "journal unavailable")
        #expect(BrokerRefusal.reason(.lineTooLarge(bytes: 9)) == "line too large")
        #expect(BrokerRefusal.reason(.finished) == "agent exited")
        #expect(BrokerRefusal.reason(.damaged(seq: 1)) == "journal unavailable")
        // What may pass, and what will not.
        #expect(!AgentBroker.isPermanent(.full))
        #expect(!AgentBroker.isPermanent(.io(errno: ENOSPC)))
        #expect(!AgentBroker.isPermanent(.io(errno: EDQUOT)))
        #expect(AgentBroker.isPermanent(.io(errno: EIO)))
        #expect(AgentBroker.isPermanent(.io(errno: EACCES)))
        #expect(AgentBroker.isPermanent(.io(errno: ENOENT)))
        #expect(AgentBroker.isPermanent(.damaged(seq: 1)))
        #expect(BrokerLog.errno(.io(errno: EIO)) == EIO)
        #expect(BrokerLog.errno(.full) == 0)
    }

    /// The broker journals with one `open`, `write` and `close` a record. This keeps the
    /// count honest; the time it takes is measured by hand and noted in the task's report.
    @Test func tenThousandLinesAreJournaledAndDeliveredInOrder() async throws {
        let b = try BrokerFixture()
        let (host, _) = try await b.attachHost(afterSeq: nil)
        let line = String(repeating: "x", count: 200)
        let started = ContinuousClock.now
        for _ in 1...10_000 { b.agent.emit(line) }
        var waited = 0
        while host.all.count < 10_001, waited < 6_000 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        let elapsed = ContinuousClock.now - started
        #expect(host.all.count == 10_001, "10 000 lines took \(elapsed)")
        #expect(host.appendsAtRecord.map(\.seq) == Array(1...10_000))
        #expect(b.files.appends == 10_000)
        if ProcessInfo.processInfo.environment["OCTOPOD_BROKER_THROUGHPUT"] != nil {
            FileHandle.standardError.write(Data("broker throughput: 10000 lines in \(elapsed)\n".utf8))
        }
        await b.shutDown()
    }
}

extension BrokerToHost {
    var isExit: Bool {
        if case .exited = self { return true }
        return false
    }
}
