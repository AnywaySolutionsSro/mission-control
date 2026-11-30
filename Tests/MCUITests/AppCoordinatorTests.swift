import Foundation
import MCClient
import MCHost
import MCProtocol
import Synchronization
import Testing
@testable import MCUI

/// A link to a pretend host: records what the app writes, answers hello with `greeting`
/// and every ping with its pong.
final class ScriptedChannel: ByteChannel, Sendable {
    private let stream: AsyncThrowingStream<Data, any Error>
    private let input: AsyncThrowingStream<Data, any Error>.Continuation
    private let written = Mutex<[ClientMessage]>([])
    private let greeting: ServerMessage?

    init(greeting: ServerMessage? = .event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions))) {
        (stream, input) = AsyncThrowingStream.makeStream()
        self.greeting = greeting
    }

    var writes: [ClientMessage] { written.withLock { $0 } }

    func lines() -> AsyncThrowingStream<Data, any Error> { stream }

    func write(_ data: Data) async throws {
        let message = try LineCodec.decode(ClientMessage.self, from: data.dropLast())
        written.withLock { $0.append(message) }
        if case .hello = message, let greeting {
            push(greeting)
        }
        // A host that announces pings answers them. Unanswered, the heartbeat would declare
        // this link dead after 30 s of wall time, which a busy run can spend in one test.
        if case .ping(let nonce) = message {
            push(.pong(nonce: nonce))
        }
    }

    func close() async {
        input.finish()
    }

    func push(_ message: ServerMessage) {
        input.yield(try! LineCodec.encode(message).dropLast())
    }
}

extension AsyncStream<ConnectionState>.Iterator {
    /// Whether the next state is a reconnect. The attempt is not compared: retries are
    /// fast now, and on a slow run several may have passed before the test looks.
    mutating func nextIsReconnecting() async -> Bool {
        if case .reconnecting = await next() { true } else { false }
    }
}

extension Heartbeat {
    /// For links to pretend hosts that never answer a ping: no beat and no deadline ever
    /// comes due, so a slow test run is not mistaken for a dead link.
    static let calm = Heartbeat(
        interval: .seconds(3600), silenceLimit: .seconds(7200), probeTimeout: .seconds(3600), helloTimeout: .seconds(3600))
}

/// How long the main-actor waits below go on: counted in polls, never in seconds.
enum MainActorWait {
    /// At least a minute of sleeping on an idle machine. A busy one stretches every poll,
    /// so the budget grows with the load instead of running out because of it.
    static let polls = 6_000
    static let pause: Duration = .milliseconds(10)
}

/// Waits until a main-actor condition holds. Every poll gives the main actor away for a
/// whole turn, so however long other tests' renders hold it (minutes, in a full parallel
/// run), the work this waits for gets its turns before the condition is read again. A
/// wall-clock deadline does not: it can pass during a single suspension, before that work
/// ran at all. False only after `MainActorWait.polls` such turns.
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<MainActorWait.polls {
        if condition() { return true }
        try? await Task.sleep(for: MainActorWait.pause)
    }
    return condition()
}

/// `eventually` under the name the presence, lock and attachment suites use.
@MainActor
func until(_ condition: () -> Bool) async -> Bool {
    await eventually(condition)
}

@MainActor
@Suite(.serialized)
struct AppCoordinatorTests {
    let center = FakeNotificationCenter()

    func router(_ model: AppModel) -> NotificationRouter {
        NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {})
    }

    func connection(to channel: ScriptedChannel) -> HostConnection {
        HostConnection(
            makeChannel: { channel }, sleep: { _ in try await Task.sleep(for: .milliseconds(5)) }, heartbeat: .calm)
    }

    @Test func messagesFlowBothWays() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let channel = ScriptedChannel()
        var roles: [AppRole] = []
        let coordinator = AppCoordinator(
            role: .client,
            model: model,
            makeConnection: { role in
                roles.append(role)
                return connection(to: channel)
            },
            host: nil,
            notifications: router(model)
        )
        let running = Task { await coordinator.start() }

        #expect(await eventually { model.connection == .connected && model.pending.count == 3 })
        #expect(roles == [.client])
        #expect(channel.writes.first == .hello(cursor: nil, features: ClientFeature.announced))

        model.approveSelected()
        model.interrupt(sessionId: Fixtures.sessions[0].id)
        // A slow run may fit a heartbeat ping in between; it is not what is checked here.
        func written() -> [ClientMessage] {
            channel.writes.filter { message in
                if case .ping = message { return false }
                return true
            }
        }
        #expect(await eventually { written().count == 7 })
        // The host announces grants: they are opened once on the link (`syncGrantsSubscription`),
        // whenever its features arrive among the rest.
        #expect(written().filter { $0 == .openGrants }.count == 1)
        #expect(written().dropFirst().filter { $0 != .openGrants } == [
            .listAgents,
            .listProjects,
            .listProjectSources,
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
            .interrupt(sessionId: Fixtures.sessions[0].id),
        ])

        let record = Fixtures.decision(30, session: "s-7f3a", headline: "Deploy", detail: "make deploy", age: 0)
        channel.push(.event(seq: 2, .decisionCreated(record)))
        #expect(await eventually { center.added.count == 1 })
        #expect(model.pending.contains { $0.id == record.id })

        await coordinator.stop()
        await running.value
        #expect(center.delegate != nil)
    }

    @Test func quittingWritesAHeldRemovalBeforeTeardown() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let channel = ScriptedChannel()
        let coordinator = AppCoordinator(
            role: .client, model: model, makeConnection: { _ in connection(to: channel) },
            host: nil, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.connection == .connected })
        model.removeProjectSource("~/old")
        #expect(model.toast?.canUndo == true)
        #expect(!channel.writes.contains(.removeProjectSource(path: "~/old", proof: nil)))
        // Committed and written; until the host answers, settling waits (here, to its limit).
        model.flushHeldAction()
        #expect(await !coordinator.settle(within: .milliseconds(100)))
        #expect(await eventually { channel.writes.contains(.removeProjectSource(path: "~/old", proof: nil)) })
        #expect(await !coordinator.settle(within: .milliseconds(50)))
        #expect(model.awaitsHostAnswer)
        // The host's new list answers it.
        channel.push(.projectSources([]))
        #expect(await coordinator.settle(within: .seconds(2)))
        coordinator.stopHost()
        await coordinator.stop()
        await running.value
    }

    @Test func drainingGivesUpAtItsLimit() async {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let coordinator = AppCoordinator(
            role: .client, model: model, makeConnection: { _ in connection(to: ScriptedChannel()) },
            host: nil, notifications: router(model)
        )
        // Not connected: nothing can be written or answered, so nothing is waited for.
        coordinator.enqueue(.listAgents)
        #expect(await coordinator.settle(within: .seconds(2)))
        model.apply(.connected) // never started: never written
        #expect(await !coordinator.settle(within: .milliseconds(20)))
        #expect(coordinator.unsent == 1)
        // Stopped: nothing will be written, so nothing is waited for.
        await coordinator.stop()
        #expect(coordinator.unsent == 0)
        #expect(await coordinator.settle(within: .seconds(2)))
    }

    @Test func sendingWhileOfflineShowsAToast() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let channel = ScriptedChannel(greeting: nil)
        let coordinator = AppCoordinator(
            role: .client, model: model, makeConnection: { _ in connection(to: channel) },
            host: nil, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { channel.writes.count == 1 })
        model.onSend(.listProjects)
        #expect(await eventually { model.toast != nil })
        #expect(model.toast?.message == "Not connected to the host — couldn’t send.")
        await coordinator.stop()
        await running.value
    }

    @Test func aHostThatCannotStartIsShownAndNothingConnects() async throws {
        // A folder that is not private: the host refuses to start.
        let root = try HostRoot(writeConfig: false)
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.root, withIntermediateDirectories: true)
        chmod(root.paths.root.path, 0o755)
        let model = AppModel()
        var connections = 0
        let coordinator = AppCoordinator(
            role: .both, model: model,
            makeConnection: { _ in
                connections += 1
                return connection(to: ScriptedChannel())
            },
            host: makeRuntime(root), notifications: router(model)
        )
        await coordinator.start()
        #expect(model.connection == .failed("Its folder must be a private (0700) directory owned by you."))
        #expect(connections == 0)
        await coordinator.stop()
    }

    @Test func startingTwiceRunsOnce() async throws {
        let model = AppModel()
        let channel = ScriptedChannel()
        var connections = 0
        let coordinator = AppCoordinator(
            role: .client, model: model,
            makeConnection: { _ in
                connections += 1
                return connection(to: channel)
            },
            host: nil, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.connection == .connected })
        await coordinator.start()
        #expect(connections == 1)
        await coordinator.stop()
        await running.value
    }

    /// `stop()` while the host is still starting: `start()` must not go on to connect.
    @Test func stoppingWhileTheHostStartsEndsStart() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let model = AppModel()
        var connections = 0
        let runtime = makeRuntime(root)
        let coordinator = AppCoordinator(
            role: .both, model: model,
            makeConnection: { _ in
                connections += 1
                return connection(to: ScriptedChannel())
            },
            host: runtime, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        await Task.yield()
        await coordinator.stop()
        await running.value
        #expect(connections == 0)
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
        await coordinator.start()
        #expect(connections == 0)
    }

    /// The Studio: the host in-process and the UI on its local control socket.
    @Test func bothRoleServesTheLocalWindowThroughTheRealHost() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let demo = root.base.appendingPathComponent("projects/demo/.git")
        try FileManager.default.createDirectory(at: demo, withIntermediateDirectories: true)
        let model = AppModel()
        let runtime = makeRuntime(root)
        let coordinator = AppCoordinator(
            role: .both, model: model,
            makeConnection: { _ in ConnectionFactory.connection(to: .local(path: runtime.controlSocketPath)) },
            host: runtime, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.connection == .connected })
        model.beginNewSession()
        #expect(await eventually { model.projects.map(\.name) == ["demo"] })
        await coordinator.stop()
        await running.value
        #expect(!FileManager.default.fileExists(atPath: root.paths.controlSocket.path))
    }
}

/// Records launches instead of starting ssh.
final class RecordingLauncher: ProcessLauncher, Sendable {
    let launches = Mutex<[[String]]>([])

    struct Refused: Error {}

    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        launches.withLock { $0.append([executable.path] + arguments) }
        throw Refused()
    }
}

@MainActor
struct ConnectionFactoryTests {
    @Test func clientsReachTheStudioOverSSH() async throws {
        let launcher = RecordingLauncher()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/mc/control.sock"))
        let model = AppModel()
        let connection = ConnectionFactory.connection(to: .ssh(config), launcher: launcher)
        await connection.start()
        var states = connection.states.makeAsyncIterator()
        _ = await states.next()
        #expect(await states.nextIsReconnecting())
        await connection.stop()
        let first = try #require(launcher.launches.withLock { $0.first })
        #expect(first.first == "/usr/bin/ssh")
        #expect(first.suffix(2) == ["me@studio.local", "nc -U '/Users/me/mc/control.sock'"])
        _ = model
    }

    @Test func endpointsFollowTheRole() throws {
        let config = try #require(ClientConfig(host: "studio", socketPath: "/s/control.sock"))
        #expect(ConnectionFactory.endpoint(role: .client, client: config, localSocket: "/l.sock") == .ssh(config))
        #expect(ConnectionFactory.endpoint(role: .both, client: config, localSocket: "/l.sock") == .local(path: "/l.sock"))
        #expect(ConnectionFactory.endpoint(role: .host, client: nil, localSocket: "/l.sock") == .local(path: "/l.sock"))
        #expect(ConnectionFactory.endpoint(role: .client, client: nil, localSocket: "/l.sock") == nil)
    }
}
