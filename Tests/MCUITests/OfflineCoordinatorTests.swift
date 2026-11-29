import AppKit
import Foundation
import MCClient
import MCHost
import MCProtocol
import Synchronization
import Testing
@testable import MCUI

/// A pretend host that answers hello with a snapshot and every ping with a pong.
final class PongChannel: ByteChannel, Sendable {
    private let stream: AsyncThrowingStream<Data, any Error>
    private let input: AsyncThrowingStream<Data, any Error>.Continuation
    private let written = Mutex<[ClientMessage]>([])
    private let answersPings: Bool

    init(answersPings: Bool = true) {
        (stream, input) = AsyncThrowingStream.makeStream()
        self.answersPings = answersPings
    }

    var writes: [ClientMessage] { written.withLock { $0 } }

    func lines() -> AsyncThrowingStream<Data, any Error> { stream }

    func write(_ data: Data) async throws {
        let message = try LineCodec.decode(ClientMessage.self, from: data.dropLast())
        written.withLock { $0.append(message) }
        switch message {
        case .hello: push(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        case .ping(let nonce) where answersPings: push(.pong(nonce: nonce))
        default: break
        }
    }

    func close() async {
        input.finish()
    }

    func push(_ message: ServerMessage) {
        input.yield(try! LineCodec.encode(message).dropLast())
    }
}

/// Hands out the given channels in order, then hangs.
final class ChannelQueue: Sendable {
    private let channels: Mutex<[any ByteChannel]>

    init(_ channels: [any ByteChannel]) {
        self.channels = Mutex(channels)
    }

    func next() async throws -> any ByteChannel {
        if let channel = channels.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
            return channel
        }
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
}

@MainActor
@Suite(.serialized)
struct OfflineCoordinatorTests {
    let center = FakeNotificationCenter()

    func router(_ model: AppModel) -> NotificationRouter {
        NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {})
    }

    func scratchCache() -> (OfflineCache, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mc-keeper-" + UUID().uuidString)
        return (OfflineCache(directory: base), base)
    }

    @Test func aWakeTriggerProbesAndADeadLinkReconnectsAtOnce() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let first = PongChannel(answersPings: false)
        let second = PongChannel()
        let queue = ChannelQueue([first, second])
        let triggers = AsyncStream<ReconnectTrigger>.makeStream()
        let coordinator = AppCoordinator(
            role: .client, model: model,
            makeConnection: { _ in
                HostConnection(
                    makeChannel: { try await queue.next() },
                    heartbeat: Heartbeat(interval: .seconds(3600), silenceLimit: .seconds(7200), probeTimeout: .milliseconds(20))
                )
            },
            host: nil, notifications: router(model), triggers: triggers.stream
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.connection == .connected })
        triggers.continuation.yield(.wake)
        #expect(await eventually { second.writes.first == .hello(cursor: 1, features: ClientFeature.announced) })
        #expect(first.writes.contains { if case .ping = $0 { true } else { false } })
        #expect(await eventually { model.connection == .connected })
        await coordinator.stop()
        await running.value
    }

    @Test func answeredPingsShowTheLatency() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let channel = PongChannel()
        let coordinator = AppCoordinator(
            role: .client, model: model,
            makeConnection: { _ in
                HostConnection(
                    makeChannel: { channel },
                    heartbeat: Heartbeat(interval: .milliseconds(10), silenceLimit: .seconds(60), probeTimeout: .seconds(1))
                )
            },
            host: nil, notifications: router(model)
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.latency != nil })
        await coordinator.stop()
        await running.value
    }

    @Test func theCacheShowsFirstRecordsTimelinesAndSavesWhenTheLinkDrops() async throws {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        let saved = CachedState(
            savedAt: Fixtures.ago(300), host: "studio", sessions: [Fixtures.sessions[0]], pending: [],
            resolved: [], timelines: []
        )
        try cache.save(saved)
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let first = PongChannel()
        let second = PongChannel()
        let queue = ChannelQueue([first, second])
        let keeper = OfflineCacheKeeper(store: OfflineCacheStore(cache: cache), host: "studio", saveInterval: .milliseconds(10))
        let restored = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        await keeper.restore(into: restored)
        #expect(restored.offlineSince == Fixtures.ago(300))
        #expect(restored.sessions == [Fixtures.sessions[0]])

        let coordinator = AppCoordinator(
            role: .client, model: model,
            makeConnection: { _ in HostConnection(makeChannel: { try await queue.next() }, heartbeat: .calm) },
            host: nil, notifications: router(model), cache: keeper
        )
        let running = Task { await coordinator.start() }
        #expect(await eventually { model.connection == .connected && model.sessions.count == Fixtures.sessions.count })
        let item = TimelineItem(id: "t-1", at: Fixtures.now, kind: .assistantText(text: "done"))
        first.push(.timeline(sessionId: "s-7f3a", items: [item], reset: true))
        #expect(await eventually { cache.load(host: "studio")?.timelines.first?.items == [item] })

        await first.close()
        #expect(await eventually { second.writes.first == .hello(cursor: 1, features: ClientFeature.announced) })
        #expect(cache.load(host: "studio")?.sessions.count == Fixtures.sessions.count)
        await coordinator.stop()
        await running.value
    }

    @Test func aKeeperWithNothingCachedShowsNothing() async {
        let (cache, base) = scratchCache()
        defer { try? FileManager.default.removeItem(at: base) }
        let keeper = OfflineCacheKeeper(store: OfflineCacheStore(cache: cache), host: "studio")
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        await keeper.restore(into: model)
        #expect(model.offlineSince == nil)
        await keeper.save(model)
        #expect(cache.load(host: "studio") == nil)
        #expect(OfflineCacheKeeper.defaultSaveInterval == .seconds(30))
    }

    @Test func clientsShareOneMasterOverMultiplexedSSH() async throws {
        let launcher = RecordingLauncher()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/mc/control.sock"))
        let directory = "/private/tmp/mc-f-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [directory]))
        let connection = ConnectionFactory.connection(to: .ssh(config), launcher: launcher, sshOptions: options)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        _ = await states.next()
        #expect(await states.nextIsReconnecting())
        await connection.checkNow()
        #expect(await eventually { launcher.launches.withLock { $0.contains { $0.contains("-O") } } })
        await connection.stop()
        let first = try #require(launcher.launches.withLock { $0.first })
        #expect(first.contains("ControlMaster=auto"))
        #expect(first.contains("ControlPath=" + directory + "/c-%C"))
    }
}

@MainActor
@Suite(.serialized)
struct SSHIdentityFactoryTests {
    struct KeyGone: Error {}

    @Test func theAppKeyRidesAndResetsItsOwnMaster() async throws {
        let launcher = RecordingLauncher()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/mc/control.sock"))
        let directory = "/private/tmp/mc-i-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [directory]))
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let connection = ConnectionFactory.connection(
            to: .ssh(config), launcher: launcher, sshOptions: options, identity: { identity })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        _ = await states.next()
        #expect(await states.nextIsReconnecting())
        await connection.checkNow()
        #expect(await eventually { launcher.launches.withLock { $0.contains { $0.contains("-O") } } })
        await connection.stop()
        let launches = launcher.launches.withLock { $0 }
        let first = try #require(launches.first)
        #expect(Array(first.dropFirst().prefix(2)) == ["-i", "/k/id"])
        // The control channel rides the key's own compressed master.
        #expect(first.contains("ControlPath=" + directory + "/k-c-%C"))
        #expect(first.contains("Compression=yes"))
        // A dead link resets both of the key's masters, and never the user's.
        #expect(await eventually { launcher.launches.withLock { $0.filter { $0.contains("-O") }.count >= 2 } })
        let resets = launcher.launches.withLock { $0.filter { $0.contains("-O") } }
        #expect(resets.contains { $0.contains("ControlPath=" + directory + "/k-%C") })
        #expect(resets.contains { $0.contains("ControlPath=" + directory + "/k-c-%C") })
        #expect(resets.allSatisfy { $0.contains("/k/id") })
    }

    @Test func withoutItsKeyNothingConnectsAndNoMasterIsTouched() async throws {
        let launcher = RecordingLauncher()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/mc/control.sock"))
        let directory = "/private/tmp/mc-i-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [directory]))
        let asked = Mutex(0)
        let connection = ConnectionFactory.connection(
            to: .ssh(config), launcher: launcher, sshOptions: options,
            identity: {
                asked.withLock { $0 += 1 }
                throw KeyGone()
            })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        _ = await states.next()
        #expect(await states.nextIsReconnecting())
        await connection.checkNow()
        // The first attempt, the reset, and the attempt after it each asked for the key.
        #expect(await eventually { asked.withLock { $0 } >= 3 })
        await connection.stop()
        #expect(launcher.launches.withLock { $0.isEmpty })
    }
}

/// "Launches" ssh as three pipes whose far ends close on terminate, like a child exiting.
final class PipeLauncher: ProcessLauncher, Sendable {
    let launches = Mutex<[[String]]>([])

    func launch(executable: URL, arguments: [String]) throws -> LaunchedProcess {
        launches.withLock { $0.append(arguments) }
        var toChild: [Int32] = [-1, -1]
        var fromChild: [Int32] = [-1, -1]
        var errors: [Int32] = [-1, -1]
        _ = pipe(&toChild)
        _ = pipe(&fromChild)
        _ = pipe(&errors)
        let farEnds = Mutex<[Int32]?>([toChild[0], fromChild[1], errors[1]])
        return LaunchedProcess(readFD: fromChild[0], writeFD: toChild[1], errorFD: errors[0], terminate: {
            farEnds.withLock { ends in
                ends?.forEach { _ = close($0) }
                ends = nil
            }
        })
    }
}

@MainActor
@Suite(.serialized)
struct SSHConnectionFactoryTests {
    @Test func aClientOpensItsChannelThroughTheSharedOptions() async throws {
        let launcher = PipeLauncher()
        let config = try #require(ClientConfig(host: "studio", socketPath: "/s/control.sock"))
        let connection = ConnectionFactory.connection(to: .ssh(config), launcher: launcher)
        await connection.start()
        // At least one: a channel that stays silent is replaced after the hello deadline.
        #expect(await eventually { launcher.launches.withLock { $0.count } >= 1 })
        await connection.stop()
        #expect(launcher.launches.withLock { $0.first?.suffix(2) } == ["studio", "nc -U '/s/control.sock'"])
    }
}

@MainActor
@Suite(.serialized)
struct RemotePartsTests {
    @Test func aClientGetsSharedSSHTriggersAndACacheThatARoleChangeClears() async throws {
        let rig = try ShellRig()
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
        rig.store.save(role: .client, clientConfig: config)
        let directory = "/private/tmp/mc-s-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let cacheBase = FileManager.default.temporaryDirectory.appendingPathComponent("mc-shell-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheBase) }
        let cache = OfflineCache(directory: cacheBase)
        try cache.save(CachedState(savedAt: Fixtures.now, host: "me@studio.local", sessions: [], pending: [], resolved: [], timelines: []))
        let triggers = AsyncStream<ReconnectTrigger>.makeStream()
        var environment = rig.environment()
        environment.sshControlDirectory = { try? SSHControlDirectory.prepare(candidates: [directory]) }
        environment.reconnectTriggers = { triggers.stream }
        environment.offlineCache = cache
        environment.authenticator = FakeAuthenticator()

        let shell = AppShell(environment: environment)
        #expect(shell.sshOptions?.controlDirectory?.path == directory)
        #expect(shell.sshMaster?.host == config.host)
        #expect(await eventually { shell.model.offlineSince == Fixtures.now })

        var committed = false
        shell.model.showUndoToast("held", commit: { committed = true }, undo: {})
        // Quitting waits for what an Undo toast held back (offline here: up to the limit).
        await shell.prepareToQuit(within: .milliseconds(50))
        #expect(committed)
        shell.prepareForTermination()
        #expect(rig.launcher.launches.withLock { $0.contains { $0.contains("-O") && $0.contains("exit") } })
        // The laptop starts locked, and a locked app keeps its role.
        await shell.lock.unlock()
        shell.changeRole()
        #expect(shell.sshOptions == nil)
        #expect(shell.sshMaster == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.file.path))
    }

    @Test func theLocalRoleHasNoRemoteParts() throws {
        let rig = try ShellRig()
        #expect(RemoteParts(endpoint: .local(path: "/l.sock"), environment: rig.environment()) == nil)
        let config = try #require(ClientConfig(host: "studio", socketPath: "/s.sock"))
        let parts = try #require(RemoteParts(endpoint: .ssh(config), environment: rig.environment()))
        #expect(parts.options == .standalone)
        #expect(parts.triggers == nil)
        #expect(parts.cache == nil)
    }

    @Test func anUnsafeControlDirectoryIsLoggedAndSkipped() {
        var logged: [String] = []
        #expect(AppEnvironment.controlDirectory(candidates: ["relative"], log: { logged.append($0) }) == nil)
        #expect(logged.count == 1)
        let directory = "/private/tmp/mc-l-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        #expect(AppEnvironment.controlDirectory(candidates: [directory], log: { logged.append($0) })?.path == directory)
    }

    @Test func liveTerminalsRideTheSharedConnection() throws {
        let directory = "/private/tmp/mc-x-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [directory]))
        let host = try #require(HostAddress("studio"))
        let command = try TerminalCommand.attach(
            sessionName: "atelier-7f3a", host: host, system: .fake(), sshOptions: options).get()
        #expect(command.arguments.first == "-t")
        #expect(command.arguments.contains("ControlPath=" + directory + "/%C"))
        #expect(command.arguments.suffix(2).first == "studio")
    }
}
