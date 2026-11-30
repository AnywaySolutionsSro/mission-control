import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// What the launcher program does, done in this process: each launch starts B2's
/// `BrokerMain` on a thread, without `--detach`, and waits for its readiness byte.
final class InProcessBrokers: Sendable {
    let power = RecordingPower()
    private let state = Mutex<(statuses: [Int32], terminators: [@Sendable () -> Void])>(([], []))

    /// The exit statuses of the brokers that have ended.
    var statuses: [Int32] { state.withLock { $0.statuses } }

    var runner: BrokerLauncher.Runner {
        { [self] request in
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: .success(self.launch(request))) }
            }
        }
    }

    private func launch(_ request: BrokerLaunchRequest) -> Int32 {
        guard let parsed = try? BrokerArguments.parse(request.arguments) else { return BrokerStatus.usage }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return BrokerStatus.spawnFailed }
        var system = BrokerSystem.live
        system.environment = request.environment
        system.power = power
        system.build = FakeBroker.build
        system.readyDescriptor = ends[1]
        system.onTerminate = { [self] handler in
            state.withLock { $0.terminators.append(handler) }
            return 0
        }
        let arguments = BrokerArguments(
            sessionId: parsed.sessionId, dataRoot: parsed.dataRoot, agent: parsed.agent, ephemeralPrefixes: parsed.ephemeralPrefixes,
            keepAwake: false, detach: false, reportsReady: true)
        let broker = system
        Thread.detachNewThread { [self] in
            let status = BrokerMain.run(arguments.argv(detach: false), system: broker)
            state.withLock { $0.statuses.append(status) }
        }
        let status = BrokerDetach.reportedStatus(ends[0], within: .seconds(120))
        close(ends[0])
        return status
    }

    /// What a `SIGTERM` does to each broker that still runs.
    func terminateAll() {
        state.withLock { $0.terminators }.forEach { $0() }
    }
}

/// A host and real brokers on a temporary data root: the real socket, the real journal and
/// a `/bin/sh` agent.
struct RoundTrip {
    static let id = FakeBroker.sessionId
    static let echo = #"while read l; do echo "got $l"; done"#

    let root: BrokerRoot
    let paths: BrokerPaths
    let brokers = InProcessBrokers()

    init() throws {
        root = try BrokerRoot()
        paths = BrokerPaths(dataRoot: root.url)
        let binary = paths.installedBinary(build: FakeBroker.build)
        try FileManager.default.createDirectory(
            at: binary.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        chmod(binary.path, 0o700)
    }

    var folder: URL { paths.agents.appendingPathComponent(Self.id, isDirectory: true) }

    func arguments(_ script: String = RoundTrip.echo) -> BrokerArguments {
        BrokerArguments(
            sessionId: Self.id, dataRoot: root.url,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"],
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: true)),
            ephemeralPrefixes: [], keepAwake: false, detach: false)
    }

    func transport(_ mode: BrokerTransport.Mode, connect: @escaping BrokerConnect = BrokerLink.connect) -> BrokerTransport {
        BrokerTransport(
            mode: mode, paths: paths, launcher: BrokerLauncher(paths: paths, runner: brokers.runner), connect: connect, build: FakeBroker.build)
    }

    var scanner: BrokerScanner { BrokerScanner(paths: paths, build: FakeBroker.build) }

    func cleanUp() {
        brokers.terminateAll()
        root.cleanUp()
    }
}

@Suite(.timeLimit(.minutes(3))) struct BrokerRoundTripTests {
    private static let crashed = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")

    private func line(_ text: String) -> Data { Data(text.utf8) }

    @Test(.realProcesses) func aRealBrokerRoundTrips() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }
        let first = h.transport(.launch(h.arguments()))
        let events = EventReader(try first.start())
        #expect(await first.replay() == nil)
        #expect(await first.failure() == nil)
        let agent = try #require(await first.identity())
        #expect(kill(agent.pid, 0) == 0)
        let one = UUID()
        try await first.write(line("1"), id: one)
        #expect(await events.next() == .line(line("got 1")))
        #expect(await first.position() == 2)
        await first.pinHandshake()
        #expect(await eventually { FileManager.default.fileExists(atPath: h.folder.appendingPathComponent("pinned-0000000000000000002.jsonl").path) })

        // The app quits: its socket closes, and the agent runs on under its broker.
        await first.detach()
        #expect(await events.rest() == [])
        #expect(kill(agent.pid, 0) == 0)
        #expect(h.brokers.statuses.isEmpty)

        // The app is back: it attaches, and the replay has both records.
        let second = h.transport(.attach(sessionId: RoundTrip.id))
        let later = EventReader(try second.start())
        let replay = try #require(await second.replay())
        #expect(replay.records.map(\.seq) == [1, 2])
        #expect(replay.records.map(\.direction) == [.hostToAgent, .agentToHost])
        #expect(replay.records.map(\.id) == [one, nil])
        #expect(replay.records.map(\.line) == [line("1"), line("got 1")])
        #expect(replay.gaps.isEmpty)
        #expect(replay.exit == nil)
        #expect(await second.identity() == agent)
        #expect(await second.position() == 2)
        // A write that is repeated with its id after the restart is not written again.
        try await second.write(line("1"), id: one)
        try await second.write(line("2"))
        #expect(await later.next() == .line(line("got 2")))
        await second.checkpoint(through: 2)
        // A scan while this host is attached finds the broker alive.
        #expect(await h.scanner.scan().map(\.kind) == [.live])

        // "End session": the broker stops the agent, says how it ended and leaves.
        let exit = await second.stop(grace: .seconds(2))
        #expect(exit.reason == .requested)
        #expect(await later.rest() == [.exited(exit)])
        #expect(await eventually { h.brokers.statuses == [BrokerStatus.ok] })
        #expect(await eventually { kill(agent.pid, 0) != 0 })
        #expect(await eventually { await h.scanner.scan().first?.kind == .dead })
        guard case .dead(RoundTrip.id, let meta?, let journal?, nil)? = await h.scanner.scan().first else {
            Issue.record("the session is not dead")
            return
        }
        #expect(meta.final)
        #expect(meta.agent == agent)
        #expect(journal.records.map(\.line) == [line("1"), line("got 1"), line("2"), line("got 2")])
        #expect(journal.exit == exit)

        // The app comes back after the broker has left: attaching reads the journal it left behind.
        let late = h.transport(.attach(sessionId: RoundTrip.id))
        let ended = EventReader(try late.start())
        #expect(await late.replay() == journal)
        #expect(await ended.rest() == [.exited(exit)])
        #expect(await late.failure() == .gone)

        // The folder holds a journal now: a new broker refuses it (73), and the host is told.
        let again = h.transport(.launch(h.arguments()))
        let none = EventReader(try again.start())
        #expect(await again.failure() == .launch(.status(BrokerStatus.unusable)))
        #expect(await none.rest() == [])
    }

    @Test(.realProcesses) func aSocketThatBreaksIsRepairedWithNothingLostOrDoubled() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }
        let links = Mutex<[BrokerLink]>([])
        let transport = h.transport(.launch(h.arguments())) { socket async throws(BrokerConnectFailure) in
            let link = try await BrokerLink.connect(socket)
            links.withLock { $0.append(link) }
            return link
        }
        let events = EventReader(try transport.start())
        _ = await transport.replay()
        try await transport.write(line("1"))
        #expect(await events.next() == .line(line("got 1")))
        // The connection breaks under the host. The broker says `busy` until it has seen that.
        links.withLock { $0.last }?.close()
        try await transport.write(line("2"))
        #expect(await events.next() == .line(line("got 2")))
        #expect(links.withLock { $0.count } >= 2)
        #expect(await transport.failure() == nil)

        // The agent ends by itself when its input closes.
        await transport.closeInput()
        let exit = AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")
        #expect(await events.rest() == [.exited(exit)])
        #expect(await eventually { h.brokers.statuses == [BrokerStatus.ok] })
        let journal = try #require(JournalReader.read(directory: h.folder, limits: .init()))
        #expect(journal.records.map(\.line) == [line("1"), line("got 1"), line("2"), line("got 2")])
        #expect(journal.exit == exit)
        #expect(await transport.stop(grace: .zero) == exit)
    }

    @Test(.realProcesses) func anApiKeyNeverReachesAnAgentStartedThroughTheLauncher() async throws {
        let h = try RoundTrip()
        defer { h.cleanUp() }
        let base = h.arguments("env; read l")
        let arguments = BrokerArguments(
            sessionId: base.sessionId, dataRoot: base.dataRoot,
            agent: TransportSpec(
                executable: base.agent.executable, arguments: base.agent.arguments,
                environment: ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "ANTHROPIC_API_KEY": "sk-ant-placeholder-0001", "OPENAI_API_KEY": "sk-placeholder-0002", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"],
                workingDirectory: base.agent.workingDirectory),
            ephemeralPrefixes: [], keepAwake: false, detach: false)
        let transport = h.transport(.launch(arguments))
        let events = EventReader(try transport.start())
        var environment: Set<String> = []
        await transport.closeInput()
        for event in await events.rest() {
            if case .line(let line) = event { environment.insert(String(decoding: line, as: UTF8.self)) }
        }
        #expect(environment.contains("HOME=/Users/someone"))
        #expect(environment.contains("CLAUDE_CONFIG_DIR=/Users/someone/.claude-work"))
        #expect(!environment.contains { $0.hasPrefix("ANTHROPIC") || $0.hasPrefix("OPENAI") || $0.contains("placeholder") })
    }

    // MARK: The socket itself

    /// Accepts the one connection that waits on a listening socket.
    private func accepted(_ listener: Int32) async -> Int32 {
        let peer = Mutex<Int32>(-1)
        _ = await eventually {
            peer.withLock { peer in
                peer = accept(listener, nil, nil)
                return peer >= 0
            }
        }
        return peer.withLock { $0 }
    }

    /// Everything the other end sent until it closed, or its first `limit` bytes.
    private func received(_ peer: Int32, upTo limit: Int = .max) async -> Data {
        let data = Mutex(Data())
        _ = await eventually {
            var chunk = [UInt8](repeating: 0, count: min(4_096, limit - data.withLock { $0.count }))
            let count = read(peer, &chunk, chunk.count)
            if count > 0 { data.withLock { $0.append(contentsOf: chunk[..<count]) } }
            return count == 0 || data.withLock { $0.count } >= limit
        }
        return data.withLock { $0 }
    }

    private func connectFailure(_ path: String) -> BrokerConnectFailure? {
        do {
            _ = try BrokerLink.live(path: path)
            return nil
        } catch {
            return error
        }
    }

    @Test func connectingSaysWhetherNobodyListensOrSomethingElseIsWrong() async throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let path = { @Sendable (name: String) in root.url.appendingPathComponent(name).path }
        // No socket file, and one that nobody listens on any more.
        #expect(throws: BrokerConnectFailure.gone) { _ = try BrokerLink.live(path: path("missing.sock")) }
        try leaveStaleSocketFile(at: path("stale.sock"))
        #expect(connectFailure(path("stale.sock")) == .gone)
        // A path that cannot be a broker's socket.
        #expect(throws: BrokerConnectFailure.rejected) { _ = try BrokerLink.live(path: "relative.sock") }
        #expect(throws: BrokerConnectFailure.rejected) { _ = try BrokerLink.live(path: "/" + String(repeating: "x", count: 200)) }
        // Something listens, and it does not run as this user.
        let listener = try BrokerServer.listen(path("live.sock"))
        defer { close(listener.descriptor) }
        #expect(throws: BrokerConnectFailure.rejected) { _ = try BrokerLink.live(path: path("live.sock"), peerUid: { _ in getuid() + 1 }) }
        #expect(throws: BrokerConnectFailure.rejected) { _ = try BrokerLink.live(path: path("live.sock"), peerUid: { _ in nil }) }
        // A folder that may not be entered: whether a broker is there is not known.
        let locked = root.url.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let hidden = try BrokerServer.listen(locked.appendingPathComponent("s.sock").path)
        defer { close(hidden.descriptor) }
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o700) }
        #expect(throws: BrokerConnectFailure.failed(errno: EACCES)) { _ = try BrokerLink.live(path: locked.appendingPathComponent("s.sock").path) }

        #expect(BrokerLink.failure(.occupied) == .rejected)
        #expect(BrokerLink.failure(.alreadyRunning) == .rejected)
        #expect(BrokerLink.failure(.system(call: "socket", code: EMFILE)) == .failed(errno: EMFILE))
        #expect(BrokerLink.failure(.system(call: "socket", code: ENOENT)) == .failed(errno: ENOENT))
        #expect(BrokerLink.failure(.system(call: "connect", code: ENOENT)) == .gone)
    }

    @Test func aLineThatDoesNotDecodeOrDoesNotFitEndsTheConnection() async throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let path = root.url.appendingPathComponent("b.sock").path
        let listener = try BrokerServer.listen(path)
        defer { close(listener.descriptor) }
        var limits = BrokerChannel.Limits()
        limits.maxLineBytes = 64

        // A message, then a line that is no message: the connection ends, and what was behind it is not read.
        let link = try BrokerLink.live(path: path, limits: limits)
        let peer = await accepted(listener.descriptor)
        defer { close(peer) }
        // The ping is read before the bad line goes out: closing drops what is still queued.
        link.send(.ping)
        let ping = Data("{\"ping\":{}}\n".utf8)
        #expect(await received(peer, upTo: ping.count) == ping)
        let lines = Data("{\"pong\":{}}\nnot json\n{\"pong\":{}}\n".utf8)
        #expect(lines.withUnsafeBytes { write(peer, $0.baseAddress, $0.count) } == lines.count)
        #expect(await link.next() == .pong)
        #expect(await link.next() == nil)
        #expect(await link.next() == nil)
        #expect(await received(peer) == Data())

        // A line that is longer than this connection reads.
        let second = try BrokerLink.live(path: path, limits: limits)
        let long = await accepted(listener.descriptor)
        defer { close(long) }
        let big = Data(("{\"refused\":{\"id\":\"" + UUID().uuidString + "\",\"reason\":\"" + String(repeating: "x", count: 100) + "\"}}\n").utf8)
        #expect(big.withUnsafeBytes { write(long, $0.baseAddress, $0.count) } == big.count)
        #expect(await second.next() == nil)

        // A message that does not fit is never sent in part: the connection closes instead.
        let third = try BrokerLink.live(path: path, limits: limits)
        let quiet = await accepted(listener.descriptor)
        defer { close(quiet) }
        third.send(.write(id: UUID(), line: Data(repeating: 0x61, count: 1_024)))
        #expect(await received(quiet).isEmpty)
        #expect(await third.next() == nil)

        // Closing ends a read.
        let fourth = try BrokerLink.live(path: path, limits: limits)
        let open = await accepted(listener.descriptor)
        defer { close(open) }
        fourth.close()
        #expect(await fourth.next() == nil)
        #expect(await received(open).isEmpty)
    }
}
