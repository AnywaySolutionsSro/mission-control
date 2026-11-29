import Foundation
import MCProtocol

/// Signing in to Codex with the ChatGPT subscription (spec §9.2, "Login"), on a short-lived
/// `codex app-server` that loads no thread: `initialize`, `initialized`,
/// `account/login/start`, then it waits for `account/login/completed`.
///
/// - Only the subscription sign-in is asked for (`CodexMethod.accountLoginStart`), and only
///   an `https` address is handed back to be opened.
/// - Every wait is bounded on the injected clock and in real time. The process is stopped
///   when the sign-in completes (with a short grace to store it), fails or times out, and
///   when the start fails.
/// - Nothing of the account is read or kept: only whether the sign-in succeeded.
public enum CodexLogin {
    /// How long the user has to finish the sign-in in the browser.
    public static let defaultLoginTimeout: Duration = .seconds(600)

    /// Starts the sign-in and returns the address to open. `completed` waits for its end and
    /// the process's stop: true only when Codex reported this sign-in as successful. It can
    /// be called more than once and from several tasks; each gets the same answer. The
    /// process is stopped when the sign-in ends or `loginTimeout` passed, called or not.
    public static func start(
        transport: any AgentTransport, clock: @escaping @Sendable () -> Date, requestTimeout: Duration = .seconds(30),
        loginTimeout: Duration = defaultLoginTimeout, log: @escaping @Sendable (String) -> Void
    ) async throws(AgentFailure) -> (url: String, completed: @Sendable () async -> Bool) {
        let flow = CodexLoginFlow(
            transport: transport, clock: clock, requestTimeout: requestTimeout, loginTimeout: loginTimeout, log: log)
        let url = try await flow.start()
        return (url, { await flow.completed() })
    }
}

/// One sign-in: the process, the requests it is waiting on and how it ended.
actor CodexLoginFlow {
    /// How often the end of the sign-in is looked for: often at first, then ever more
    /// rarely, up to `maxTick`. A sign-in in a browser takes seconds to minutes.
    static let tick: Duration = .milliseconds(20)
    static let maxTick: Duration = .milliseconds(500)
    /// What the process gets to finish writing the new sign-in after it reported success.
    static let completedGrace: Duration = .seconds(2)
    static let completedMethod = "account/login/completed"
    static let subscription = "chatgpt"
    static let maxEarly = 8

    private let transport: any AgentTransport
    private let clock: @Sendable () -> Date
    private let requestTimeout: Duration
    private let loginTimeout: Duration
    private let log: @Sendable (String) -> Void

    private var correlator = RPCCorrelator()
    private var loginId: String?
    /// Ends read before the login id was known, by the id they name.
    private var early: [String: Bool] = [:]
    /// How the sign-in ended, once it has.
    private var outcome: Bool?
    private var finishing: Task<Bool, Never>?
    private var processEnded = false

    init(
        transport: any AgentTransport, clock: @escaping @Sendable () -> Date, requestTimeout: Duration, loginTimeout: Duration,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.transport = transport
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.loginTimeout = loginTimeout
        self.log = log
    }

    func start() async throws(AgentFailure) -> String {
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            throw .launchFailed("spawn")
        }
        Task { await self.read(lines) }
        do {
            return try await begin()
        } catch {
            log("codex login: start failed: \(CodexSession.code(of: error))")
            _ = await transport.stop(grace: .zero)
            throw error
        }
    }

    private func begin() async throws(AgentFailure) -> String {
        let hello = try await request(.initialize)
        let agent = WireField.string(hello, "userAgent") ?? ""
        guard CodexVersionGate.check(userAgent: agent) else {
            let found = CodexVersionGate.version(userAgent: agent)?.description ?? CodexSession.unknownVersion
            throw .versionUnsupported(found: found, supported: CodexVersionGate.supported)
        }
        try await write(.initialized)
        let reply = try await request(.accountLoginStart)
        guard WireField.string(reply, "type") == Self.subscription, let id = WireField.id(reply, "loginId"),
              let url = CodexReplies.url(WireField.string(reply, "authUrl"))
        else { throw .handshakeFailed("login reply") }
        loginId = id
        if let success = early[id] {
            outcome = success
            log("codex login: \(success ? "completed" : "failed")")
        }
        early = [:]
        // The time allowed runs from here, not from when the waiting task first runs.
        let deadline = clock().addingTimeInterval(CodexSession.seconds(loginTimeout))
        let realDeadline = ContinuousClock.now + loginTimeout
        finishing = Task { await self.finish(id, deadline: deadline, realDeadline: realDeadline) }
        return url
    }

    /// How the sign-in ended: true only when Codex reported it as successful. The wait ends
    /// after `loginTimeout` at the latest, on the clock and in real time; a sign-in that did
    /// not end by then is cancelled. The process is stopped either way, whether or not
    /// anybody asks.
    func completed() async -> Bool {
        await finishing?.value ?? false
    }

    private func finish(_ loginId: String, deadline: Date, realDeadline: ContinuousClock.Instant) async -> Bool {
        var wait = Self.tick
        while outcome == nil, !processEnded, clock() < deadline, ContinuousClock.now < realDeadline {
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, Self.maxTick)
        }
        if outcome == nil, !processEnded {
            log("codex login: timed out")
            do {
                try await write(.request(id: .number(correlator.next()), .accountLoginCancel(loginId: loginId)))
            } catch {
                log("codex login: cancel not written: \(CodexSession.code(of: error))")
            }
        }
        // After a success Codex still stores what it was given: its input is closed and it
        // gets a moment to exit by itself.
        _ = await transport.stop(grace: outcome == true ? Self.completedGrace : .zero)
        return outcome ?? false
    }

    // MARK: Lines

    private func read(_ lines: AsyncStream<TransportEvent>) async {
        for await event in lines {
            guard case .line(let data) = event, let message = JSONRPCMessage.decode(data) else { continue }
            switch message {
            case .result(.number(let id), let value): correlator.resolve(id, .result(value))
            case .error(.number(let id)?, let code, let text): correlator.resolve(id, .error(code: code, message: text))
            case .notification(Self.completedMethod, let params): ended(params)
            default: break
            }
        }
        processEnded = true
        correlator.failAll(.notRunning)
    }

    /// `account/login/completed` for this sign-in. Another sign-in's end is not this one's.
    /// One that is read before the reply to `account/login/start` was handled is kept until
    /// the login id is known (at most `maxEarly` of them).
    private func ended(_ params: JSONValue) {
        guard outcome == nil, let named = WireField.id(params, "loginId") else { return }
        let success = WireField.bool(params, "success") == true
        guard let loginId else {
            if early.count < Self.maxEarly, early[named] == nil { early[named] = success }
            return
        }
        guard named == loginId else { return }
        outcome = success
        log("codex login: \(success ? "completed" : "failed")")
    }

    // MARK: Requests

    private func request(_ method: CodexMethod) async throws(AgentFailure) -> JSONValue {
        let id = correlator.next()
        _ = correlator.open(id, name: method.name, deadline: clock().addingTimeInterval(CodexSession.seconds(requestTimeout)))
        let watchdog = Task { await self.watch(id, name: method.name) }
        defer { watchdog.cancel() }
        do {
            try await write(.request(id: .number(id), method))
        } catch {
            correlator.discard(id)
            throw error
        }
        switch await withCheckedContinuation({ correlator.await(id, $0) }) {
        case .result(let value): return value
        case .error(let code, _): throw CodexSession.refusal(code)
        case .failed(let failure): throw failure
        }
    }

    /// Fails request `id` once its deadline passed on the clock, or `requestTimeout` of real
    /// time went by. One request is open at a time.
    private func watch(_ id: Int64, name: String) async {
        let realDeadline = ContinuousClock.now + requestTimeout
        while !Task.isCancelled, correlator.expire(at: clock()) == 0 {
            guard ContinuousClock.now < realDeadline else {
                correlator.resolve(id, .failed(.timedOut(name)))
                return
            }
            try? await Task.sleep(for: Self.tick)
        }
    }

    /// One line, with the write itself bounded by `requestTimeout` of real time.
    private func write(_ message: JSONRPCMessage) async throws(AgentFailure) {
        let line = try CodexSession.line(of: message)
        let outcome = await BoundedWork.run(within: requestTimeout) { [transport] () -> Bool in
            (try? await transport.write(line)) != nil
        }
        switch outcome {
        case .finished(true): return
        case .finished(false): throw .notRunning
        case .late: throw .timedOut(CodexSession.writeStep)
        }
    }
}
