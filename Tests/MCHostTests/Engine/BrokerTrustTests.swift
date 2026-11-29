import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF1 (Z0 I-1, I-2, M-3): a session whose broker folder the start could not judge keeps its
/// agent, an attach that fails keeps its session unreachable, and a journal is deleted only
/// once it was read to its end.
@Suite(.timeLimit(.minutes(1)))
struct BrokerTrustTests {
    private static let node = "/usr/bin/node"

    /// The notices of the session's conversation, as a client that starts watching now reads them.
    private func notices(_ id: String, on host: DurableRig.Host, rig: DurableRig) async -> [String] {
        guard let session = ((try? rig.store.sessions()) ?? []).first(where: { $0.id == id }) else { return [] }
        let watcher = TimelineRecorder()
        await host.timeline.watch(session, after: nil, client: watcher.client)
        await host.timeline.unwatch(sessionId: id, clientId: watcher.id)
        return watcher.messages.flatMap { message -> [String] in
            guard case .timeline(_, let items, _) = message else { return [] }
            return items.compactMap { item in
                guard case .notice(let text) = item.kind else { return nil }
                return text
            }
        }
    }

    // MARK: I-1

    @Test func aSessionWhoseFolderCannotBeTrustedKeepsItsAgentAndCanBeEnded() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        // Nothing in the folder is believed, and nothing is reaped on a guess.
        #expect(rig.killed.all.isEmpty)
        #expect(rig.status(id) == .interrupted)
        #expect(await second.engine.isUnreachable(id))
        #expect(await notices(id, on: second, rig: rig).last == HostEngine.untrustedFolderNotice)
        // Nothing is started for it: a resume looks again and finds the same folder.
        let launches = rig.agents.all.count
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
        #expect(rig.agents.all.count == launches)
        // "End session" stops the agent the store recorded, and leaves the folder alone, for
        // housekeeping to list.
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        #expect(rig.killed.all == ["\(DurableRig.agent.pgid):\(SIGKILL)"])
        #expect(rig.brokers.removed.isEmpty)
        #expect(rig.status(id) == nil)
        #expect(try rig.store.setAsideSessions() == [id])
    }

    @Test func anUntrustedSessionWhoseRecordedAgentOutlivesItsKillIsKept() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let second = try await rig.host()
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        // A later look finds the folder untrusted: the end stops the recorded agent.
        rig.brokers.entries = [.invalid(folder: id)]
        rig.survivesKill.set()
        #expect(await second.engine.handle(.retire(sessionId: id)) != [])
        #expect(rig.status(id) == .interrupted)
        #expect(await second.engine.isUnreachable(id))
        #expect(rig.lines.contains("the recorded agent of session \(id) still runs"))
    }

    @Test func anUntrustedSessionIsNotEndedWhenTheStoreCannotSayWhatRuns() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN process_executable TO gone")
        #expect(await second.engine.reapRecorded(of: id) == false)
        #expect(rig.lines.contains("reading the recorded agent of session \(id) failed"))
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN gone TO process_executable")
        // The agent recorded at its launch no longer runs: nothing is left to stop.
        #expect(await second.engine.reapRecorded(of: id))
        // Without a recorded agent nothing proves that none runs.
        try rig.store.saveProcess(nil, executable: nil, sessionId: id)
        #expect(await second.engine.reapRecorded(of: id) == false)
        #expect(rig.lines.contains("no agent is recorded for session \(id)"))
        #expect(rig.killed.all.isEmpty)
    }

    @Test func aLaunchThatFindsAnUntrustedFolderSaysSo() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = DriveScripts.sessionId(1)
        rig.agents.prepare = { stub in
            stub.startFailure = .launchFailed("broker")
            stub.transportFailure = .launch(.timedOut)
        }
        rig.brokers.entries = [.invalid(folder: id)]
        #expect(await first.engine.handle(.startSession(projectPath: rig.project, prompt: nil, permissionMode: .rules, agent: .claude)) != [])
        #expect(await first.engine.isUnreachable(id))
        // It says why; with no agent recorded, the roll-back keeps it and says so too.
        #expect(await notices(id, on: first, rig: rig).contains(HostEngine.untrustedFolderNotice))
        #expect(rig.status(id) == .interrupted)
    }

    @Test func aSessionWhoseFolderWasNotJudgedKeepsItsAgent() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        let other = try await rig.startSession(on: first)
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        // Beyond the scan's bound: not looked at, so not reaped. Names of no session are ignored.
        rig.brokers.unjudged = [id, "not-a-session"]
        let second = try await rig.host()
        #expect(rig.killed.all.isEmpty)
        #expect(await second.engine.isUnreachable(id))
        #expect(await !second.engine.isUnreachable(other))
        #expect(rig.lines.contains("2 broker folders were not looked at"))
        // A look at its folder alone finds nothing: it may start again.
        rig.brokers.unjudged = []
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
    }

    @Test func noAgentIsReapedWhenTheBrokerFoldersCannotBeRead() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        rig.brokers.unreadable = true
        rig.brokers.entries = [.unreachable(sessionId: id, meta: nil)]
        let second = try await rig.host()
        #expect(rig.killed.all.isEmpty)
        #expect(await second.engine.isUnreachable(id))
        #expect(rig.lines.contains("the broker folders could not be looked at"))
        #expect(await notices(id, on: second, rig: rig).last == HostEngine.agentsUnreadableNotice)
        // End is refused, and says why for as long as the folder cannot be read.
        #expect(await second.engine.handle(.retire(sessionId: id)) != [])
        #expect(await notices(id, on: second, rig: rig).last == HostEngine.agentsUnreadableNotice)
        // Readable again: the session can start.
        rig.brokers.entries = []
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(await second.engine.notStoppedNotice(of: id) == HostEngine.notStoppedNotice)
    }

    // MARK: I-2

    @Test func anAttachThatFailsAfterItsStartLeavesTheSessionUnreachable() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        // This run has no broker program: a launch would be a process of the host's own.
        rig.brokers.launches = false
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        // The attach reaches the broker and fails before its greeting.
        rig.agents.prepare = { $0.endsAfterReplay = true }
        let second = try await rig.host()
        #expect(await second.engine.isUnreachable(id))
        // Each start looks again and attaches; none runs a second agent beside the broker's.
        for _ in 0..<2 {
            #expect(await second.engine.handle(.resumeSession(sessionId: id)) != [])
            #expect(await second.engine.isUnreachable(id))
        }
        let attached = rig.agents.all.dropFirst().allSatisfy { $0.isAttached }
        #expect(attached)
        #expect(await notices(id, on: second, rig: rig).filter { $0 == HostEngine.notReattachedNotice }.count == 1)
    }

    @Test func aLaunchWithoutTheBrokerProgramLooksForABrokerFirst() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        // A later run without the broker program, which did not attach the session at its start.
        rig.brokers.launches = false
        let second = try await rig.host()
        rig.brokers.entries = [.live(sessionId: id, meta: FakeBrokers.meta(id))]
        rig.agents.prepare = { $0.replay = [.ready(DurableRig.ready)] }
        try rig.store.upsert(try #require(try rig.store.sessions().first { $0.id == id }).with(status: .interrupted, lastActivity: rig.clock.now))
        #expect(await second.engine.handle(.resumeSession(sessionId: id)) == [])
        #expect(try #require(rig.agents.last(of: id)).isAttached)
        #expect(await !second.engine.isUnreachable(id))
        // With no broker there, it launches as the host's own process.
        rig.brokers.entries = []
        let third = try await rig.host()
        let other = try await rig.startSession(on: third)
        #expect(try #require(rig.agents.last(of: other)).transport == nil)
    }

    // MARK: Set aside

    /// An untrusted folder and no recorded agent: nothing can prove the agent stopped. The
    /// first end offers to set the session aside; the next one does: the session ends, the
    /// folder stays, and housekeeping lists it for the user's click, never automatically.
    @Test func anUntrustedSessionWithNoRecordedAgentIsSetAsideOnTheSecondEnd() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(nil, executable: nil, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        let folder = try Self.untrustedFolder(id, in: rig)
        #expect(await second.engine.handle(.retire(sessionId: id)) == [.error(AgentFailure.refused(HostEngine.notStoppedCode).message)])
        #expect(await notices(id, on: second, rig: rig).last == HostEngine.setAsideOfferNotice)
        #expect(rig.status(id) == .interrupted)
        #expect(try rig.store.setAsideSessions().isEmpty)
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        #expect(rig.status(id) == nil)
        #expect(try rig.store.setAsideSessions() == [id])
        #expect(rig.killed.all.isEmpty)
        #expect(rig.brokers.removed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        let listed = await second.engine.currentScanner().helperFolders()
        #expect(listed.map(\.cleanupClass) == [.needsReview])
        #expect(listed.first?.item.kind == .helperFolder)
        #expect(listed.first?.item.isAutomatic == false)
        #expect(listed.first?.item.note == LeftoverScanner.setAsideNote)
        #expect(await second.engine.currentScanner().helperFolder(at: listed.first?.item.path ?? "") != nil)
        // A folder that became a link is never touched; one whose session is back, or that
        // is gone, is not listed.
        let linked = DriveScripts.sessionId(77)
        try FileManager.default.createSymbolicLink(
            at: rig.paths.root.appendingPathComponent("agents/\(linked)"), withDestinationURL: rig.base)
        try rig.store.setAside(sessionId: linked, at: rig.clock.now)
        try rig.store.setAside(sessionId: DriveScripts.sessionId(78), at: rig.clock.now)
        // One in use (a process holds its lock) is never touched; one a scan could judge
        // again (no `meta.json`) is the engine's and not listed.
        let busy = DriveScripts.sessionId(79)
        let busyFolder = try Self.untrustedFolder(busy, in: rig)
        var held: HostLock? = try HostLock.acquire(at: busyFolder.appendingPathComponent(BrokerMain.lockName))
        defer { held = nil }
        try rig.store.setAside(sessionId: busy, at: rig.clock.now)
        let judgeable = DriveScripts.sessionId(80)
        try FileManager.default.createDirectory(
            at: rig.paths.root.appendingPathComponent("agents/\(judgeable)"), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try rig.store.setAside(sessionId: judgeable, at: rig.clock.now)
        let found = await second.engine.currentScanner().helperFolders()
        #expect(found.map(\.cleanupClass).sorted { $0.rawValue < $1.rawValue } == [.needsReview, .never, .never])
        #expect(found.contains { $0.item.note == LeftoverScanner.setAsideInUseNote })
        #expect(!found.contains { $0.item.path.hasSuffix(judgeable) })
        // At removal the folder is looked at again: one in use by then is left alone.
        let scanner = await second.engine.currentScanner()
        try Data().write(to: try BrokerPaths(dataRoot: rig.paths.root).socket(id))
        #expect(scanner.helperFolder(at: folder.path)?.cleanupClass == .never)
        #expect(held != nil)
    }

    /// A private folder of the session whose `meta.json` cannot be read: what a scan calls `invalid`.
    static func untrustedFolder(_ id: String, in rig: DurableRig) throws -> URL {
        let folder = rig.paths.root.appendingPathComponent("agents/\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(rig.paths.root.appendingPathComponent("agents").path, 0o700)
        try Data("not json".utf8).write(to: folder.appendingPathComponent(BrokerPaths.metaName))
        return folder
    }

    /// Z0 review: only "End session" makes or takes the offer.
    @Test func onlyEndingSetsASessionAside() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(nil, executable: nil, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        let session = try #require(try rig.store.sessions().first { $0.id == id })
        for _ in 0..<2 {
            await #expect(throws: AgentFailure.refused(HostEngine.notStoppedCode)) { try await second.engine.restart(session) }
        }
        #expect(try rig.store.setAsideSessions().isEmpty)
        #expect(rig.lines.contains("only ending it can set it aside"))
        // A restart made no offer: one End only offers.
        #expect(await second.engine.handle(.retire(sessionId: id)) != [])
        #expect(rig.status(id) == .interrupted)
        #expect(try rig.store.setAsideSessions().isEmpty)
    }

    @Test func anOfferIsNotTakenUpWhenTheStoreCannotRecordIt() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(nil, executable: nil, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        #expect(await second.engine.endUntrusted(id, ending: true) == false)
        try rig.store.rawDatabase.execute("ALTER TABLE set_aside_folders RENAME TO gone")
        #expect(await second.engine.endUntrusted(id, ending: true) == false)
        #expect(rig.lines.contains("setting session \(id) aside failed"))
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME COLUMN process_executable TO gone")
        #expect(await second.engine.endUntrusted(id, ending: true) == false)
        #expect(rig.lines.contains("reading the recorded agent of session \(id) failed"))
    }

    @Test func theStoreKeepsTheNewestSetAsideSessions() throws {
        let store = try Store(path: ":memory:")
        for index in 0..<(Store.maxSetAside + 2) {
            try store.setAside(sessionId: "s-\(index)", at: Date(timeIntervalSince1970: Double(index)))
        }
        let kept = try store.setAsideSessions()
        #expect(kept.count == Store.maxSetAside)
        #expect(kept.first == "s-\(Store.maxSetAside + 1)")
        #expect(!kept.contains("s-0"))
    }

    // MARK: M-11

    /// A gone broker's journal that recorded a clean exit is the agent's end, not a lost
    /// contact: the session is not held, and its recorded process is forgotten.
    @Test func aCleanExitFromAGoneBrokersJournalIsAnExit() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        try rig.store.saveProcess(DurableRig.agent, executable: Self.node, sessionId: id)
        let stub = try #require(rig.agents.last(of: id))
        stub.transport?.failureValue = .gone
        stub.emit(.exited(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")))
        #expect(await eventually { (try? rig.store.recordedProcesses())?.isEmpty == true })
        #expect(await !host.engine.isUnreachable(id))
        #expect(await !notices(id, on: host, rig: rig).contains(HostEngine.lostContactNotice))
        #expect(!rig.lines.contains("lost the broker of session \(id)"))
    }

    @Test func aCrashFromAGoneBrokersJournalStaysALostContact() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let stub = try #require(rig.agents.last(of: id))
        stub.transport?.failureValue = .gone
        stub.emit(.exited(AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")))
        #expect(await eventually { await host.engine.isUnreachable(id) })
        #expect(rig.lines.contains("lost the broker of session \(id)"))
    }

    @Test func removingASessionIsAllOrNothing() throws {
        let store = try Store(path: ":memory:")
        try store.upsert(SessionInfo(id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil))
        try store.saveTerminalProcesses([DurableRig.agent], sessionId: "s")
        try store.rawDatabase.execute("ALTER TABLE session_policies RENAME TO gone")
        #expect(throws: (any Error).self) { try store.removeSession(id: "s") }
        // The deletes before the failing one were rolled back.
        #expect(try store.sessions().map(\.id) == ["s"])
        #expect(try store.terminalProcesses(sessionId: "s") == [DurableRig.agent])
    }
}
