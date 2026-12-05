import Foundation
import MCClient
import MCHost
import MCProtocol

/// Where the window's connection goes: the local control socket (roles `host` and `both`)
/// or the Studio's, through `ssh … nc -U` (role `client`). Same protocol either way.
public enum Endpoint: Equatable, Sendable {
    case local(path: String)
    case ssh(ClientConfig)
}

public enum ConnectionFactory {
    /// Nil for a client that has no Studio configured yet.
    public static func endpoint(role: AppRole, client: ClientConfig?, localSocket: String) -> Endpoint? {
        guard role == .client else { return .local(path: localSocket) }
        return client.map(Endpoint.ssh)
    }

    /// A connection that (re)opens a channel to `endpoint` with backoff. Over ssh it uses
    /// `sshOptions` (with multiplexing, the control channel has its own compressed master
    /// per Studio and key), and a link found dead also closes the key's masters, so the next
    /// attempt starts a fresh TCP connection.
    /// `identity` is asked before every ssh connection: the app's own key (G5), nil for
    /// the user's ssh setup, or an error that refuses the connection.
    public static func connection(
        to endpoint: Endpoint,
        launcher: any ProcessLauncher = SSHChannel.defaultLauncher,
        sshOptions: SSHOptions = .standalone,
        identity: @escaping @Sendable () throws -> SSHIdentity? = { nil }
    ) -> HostConnection {
        switch endpoint {
        case .local(let path):
            return HostConnection(makeChannel: { try LocalSocketChannel(path: path) })
        case .ssh(let config):
            return HostConnection(
                makeChannel: {
                    try SSHChannel(
                        host: config.host, socketPath: config.socketPath, launcher: launcher,
                        options: sshOptions.with(identity: try identity()))
                },
                resetTransport: {
                    // The master of the key in use now; with the key unavailable nothing connects.
                    guard let options = try? sshOptions.with(identity: identity()) else { return }
                    await SSHMaster(host: config.host, options: options, launcher: launcher).exit()
                }
            )
        }
    }
}

/// Runs the app for one role: starts the in-process host when there is one, then pipes
/// the connection's messages, states and latencies into the model (and new decisions into
/// notifications), the model's outgoing messages into the connection, in order, and each
/// reconnect trigger (wake, network change) into a check of the link.
@MainActor
public final class AppCoordinator {
    static let notConnectedMessage = "Not connected to the host — couldn’t send."

    public let role: AppRole
    private let model: AppModel
    private let makeConnection: @MainActor (AppRole) -> HostConnection
    private let host: HostRuntime?
    private let notifications: NotificationRouter
    private let triggers: AsyncStream<ReconnectTrigger>?
    private let cache: OfflineCacheKeeper?
    private let outbox: AsyncStream<ClientMessage>
    private let outboxSink: AsyncStream<ClientMessage>.Continuation
    private var connection: HostConnection?
    /// Messages queued and not yet written (or failed).
    private(set) var unsent = 0
    private var started = false
    private var stopped = false

    public init(
        role: AppRole,
        model: AppModel,
        makeConnection: @escaping @MainActor (AppRole) -> HostConnection,
        host: HostRuntime?,
        notifications: NotificationRouter,
        triggers: AsyncStream<ReconnectTrigger>? = nil,
        cache: OfflineCacheKeeper? = nil
    ) {
        self.role = role
        self.model = model
        self.makeConnection = makeConnection
        self.host = host
        self.notifications = notifications
        self.triggers = triggers
        self.cache = cache
        (outbox, outboxSink) = AsyncStream.makeStream()
    }

    /// Runs until `stop()`. A host that cannot start is shown as a failed connection and
    /// nothing connects. Calling it again, or after `stop()`, does nothing.
    public func start() async {
        guard !started else { return }
        started = true
        if let host {
            do {
                try await host.start()
            } catch {
                model.apply(.failed(error.message))
                return
            }
        }
        // stop() may have run while the host was starting.
        guard !stopped else {
            host?.stop()
            return
        }
        await cache?.restore(into: model)
        let connection = makeConnection(role)
        self.connection = connection
        model.onSend = { [weak self] in self?.enqueue($0) }
        await connection.start()
        await withDiscardingTaskGroup { group in
            group.addTask { await self.notifications.activate() }
            group.addTask { await self.pumpMessages(connection) }
            group.addTask { await self.pumpOutbox(connection) }
            group.addTask { await self.pumpLatencies(connection) }
            group.addTask { await self.pumpFeatures(connection) }
            if let triggers {
                group.addTask { await Self.pumpTriggers(triggers, into: connection) }
            }
            if let cache {
                group.addTask { await cache.run(self.model) }
            }
            // The states end only when the connection stops; the rest then stops too.
            await pumpStates(connection)
            group.cancelAll()
        }
        await cache?.save(model)
    }

    /// Stops every session's agent on this Mac's host and waits for it. For quitting, while
    /// the app can still wait: an agent left running would be an orphan of this run.
    public func stopHostSessions() async {
        await host?.stopSessions()
    }

    /// Stops the host at once (its sockets are removed) and keeps `start()` from starting
    /// it later. For quitting, where `stop()` could not finish.
    public func stopHost() {
        stopped = true
        host?.stop()
    }

    /// Applies the host's edited config in place; false without a running host here.
    public func reloadHostConfig() async -> Bool {
        await host?.reloadConfig() ?? false
    }

    /// The devices that have connected to the host here through `mc-relay`.
    public func hostClients() async -> [ClientDevice] {
        await host?.clients() ?? []
    }

    /// The phone test push; `.unavailable` without a running host here.
    public func testPhoneApprovals() async -> PhoneApprovals.TestOutcome {
        await host?.testPhone() ?? .unavailable
    }

    /// Ends the connection and the host; `start()` then returns.
    public func stop() async {
        stopped = true
        // Nothing queued is written any more: nothing to wait for.
        unsent = 0
        outboxSink.finish()
        await connection?.stop()
        host?.stop()
    }

    private func pumpStates(_ connection: HostConnection) async {
        for await state in connection.states {
            let wasConnected = model.connection == .connected
            model.apply(state)
            if wasConnected, state != .connected {
                await cache?.save(model)
            }
            if state == .connected {
                AppModel.connectRequests.forEach { enqueue($0) }
            }
        }
    }

    private func pumpMessages(_ connection: HostConnection) async {
        for await message in connection.messages {
            model.apply(message)
            if let probe = model.probe {
                probe.messages.noteApplied(
                    MessageTally.kind(of: message), items: MessageTally.items(in: message), at: .now)
            }
            cache?.record(message, at: Date())
            await notifications.handle(message)
        }
    }

    private func pumpLatencies(_ connection: HostConnection) async {
        for await latency in connection.latencies {
            model.apply(latency: latency)
        }
    }

    private func pumpFeatures(_ connection: HostConnection) async {
        for await features in connection.features {
            model.apply(hostFeatures: features)
        }
    }

    private static func pumpTriggers(_ triggers: AsyncStream<ReconnectTrigger>, into connection: HostConnection) async {
        for await _ in triggers {
            await connection.checkNow()
        }
    }

    private func pumpOutbox(_ connection: HostConnection) async {
        for await message in outbox {
            do {
                try await connection.send(message)
            } catch {
                model.showToast(.error, Self.notConnectedMessage)
                model.sendFailed(message)
            }
            unsent = max(0, unsent - 1)
        }
    }

    func enqueue(_ message: ClientMessage) {
        model.probe?.messages.noteSent(message.requestName, at: .now)
        unsent += 1
        outboxSink.yield(message)
    }

    /// Waits, at most `limit`, until every message queued so far was written to the
    /// connection (or failed) and the host has answered every removal sent from an Undo
    /// toast (`AppModel.awaitsHostAnswer`). True when nothing is left to wait for. Stopping
    /// or losing the connection ends the wait. Quitting uses it before the connection is torn down.
    public func settle(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !isSettled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return isSettled
    }

    /// Nothing left to wait for: stopped, not connected (no write or answer can come), or
    /// everything written and answered.
    private var isSettled: Bool {
        stopped || model.connection != .connected || (unsent == 0 && !model.awaitsHostAnswer)
    }
}
