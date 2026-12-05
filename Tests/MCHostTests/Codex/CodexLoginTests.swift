import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: signing in to Codex on a short-lived app-server that loads no thread (`CodexLogin`).
@Suite(.timeLimit(.minutes(2))) struct CodexLoginTests {
    typealias S = CodexStep

    static let login = "00000000-0000-4000-8000-0000000000a1"
    static let url = "https://auth.example/oauth/authorize?state=abc"
    static let fixture = AgentScript.fixture("codex/login").steps

    /// The script up to and with the reply to `account/login/start`.
    static var start: [AgentScript.Step] { Array(fixture.dropLast()) }

    static func completed(_ id: JSONValue, success: Bool = true) -> AgentScript.Step {
        S.note("account/login/completed", ["loginId": id, "success": .bool(success), "error": .null])
    }

    private func methods(_ transport: ScriptedTransport) -> [String?] {
        transport.written.map { $0["method"]?.stringValue }
    }

    private func begin(
        _ steps: [AgentScript.Step], clock: CodexClock = CodexClock(), requestTimeout: Duration = .seconds(30),
        loginTimeout: Duration = CodexLogin.defaultLoginTimeout
    ) async throws(AgentFailure) -> (transport: ScriptedTransport, url: String, completed: @Sendable () async -> Bool) {
        let transport = ScriptedTransport(AgentScript(steps: steps), recordsIssues: false)
        let login = try await CodexLogin.start(
            transport: transport, clock: { clock.read() }, requestTimeout: requestTimeout, loginTimeout: loginTimeout, log: { _ in })
        return (transport, login.url, login.completed)
    }

    private func failure(_ steps: [AgentScript.Step], clock: CodexClock = CodexClock(), requestTimeout: Duration = .seconds(30)) async
        -> (AgentFailure?, ScriptedTransport)
    {
        let transport = ScriptedTransport(AgentScript(steps: steps), recordsIssues: false)
        do {
            _ = try await CodexLogin.start(transport: transport, clock: { clock.read() }, requestTimeout: requestTimeout, log: { _ in })
            return (nil, transport)
        } catch {
            return (error, transport)
        }
    }

    // MARK: The sign-in

    @Test func loginNeedsNoThread() async throws {
        let log = CodexLog()
        let transport = ScriptedTransport(.fixture("codex/login"))
        let clock = CodexClock()
        let login = try await CodexLogin.start(transport: transport, clock: { clock.read() }, log: { log.add($0) })
        #expect(login.url == Self.url)
        #expect(await login.completed())
        #expect(methods(transport) == ["initialize", "initialized", "account/login/start"])
        // Only the subscription sign-in is asked for.
        #expect(transport.written.last?["params"] == ["type": "chatgpt"])
        #expect(transport.stopCalls == 1)
        #expect(log.lines == ["codex login: completed"])
        // Asked again, the answer is the same and nothing more is done.
        #expect(await login.completed())
        #expect(transport.stopCalls == 1)
    }

    @Test func aSignInThatFailedIsNotASuccess() async throws {
        let flow = try await begin(Self.start + [Self.completed(.string(Self.login), success: false)])
        #expect(await flow.completed() == false)
        #expect(flow.transport.stopCalls == 1)
    }

    /// Only the end of this sign-in counts: another one's, or one that names none, is not it.
    @Test func anotherSignInsEndIsNotThisOnes() async throws {
        let other = "00000000-0000-4000-8000-0000000000a2"
        let steps = Self.start + [
            Self.completed(.string(other)), Self.completed(.null), Self.completed(7), Self.completed(.string(Self.login), success: false),
            Self.completed(.string(Self.login)),
        ]
        let flow = try await begin(steps)
        // The first end for this sign-in stands.
        #expect(await flow.completed() == false)
    }

    /// A hand-driven app-server that answers `initialize`, and feeds `ends` before its reply
    /// to `account/login/start`: the ends are read before the session knows its login id.
    private func early(_ ends: [JSONValue], clock: CodexClock = CodexClock(), log: CodexLog = CodexLog()) async throws
        -> (transport: CodexHandTransport, completed: @Sendable () async -> Bool)
    {
        let transport = CodexHandTransport()
        transport.silence()
        transport.onWrite { [transport] line in
            let id = line["id"] ?? .null
            if line["method"] == "initialize" { transport.feed(["id": id, "result": ["userAgent": "octopod/0.172.0"]]) }
            if line["method"] == "account/login/start" {
                for end in ends { transport.feed(["method": "account/login/completed", "params": end]) }
                transport.feed(["id": id, "result": ["type": "chatgpt", "loginId": .string(Self.login), "authUrl": .string(Self.url)]])
            }
            return nil
        }
        let login = try await CodexLogin.start(transport: transport, clock: { clock.read() }, log: { log.add($0) })
        return (transport, login.completed)
    }

    @Test func anEndReadBeforeTheLoginIsKnownStillCounts() async throws {
        let succeeded = try await early([["loginId": "another", "success": false], ["loginId": .string(Self.login), "success": true]])
        #expect(await succeeded.completed())
        #expect(succeeded.transport.stopCalls == 1)
        // The first end that names the login stands, as it does once the login is known.
        let failed = try await early([["loginId": .string(Self.login), "success": false], ["loginId": .string(Self.login), "success": true]])
        #expect(await failed.completed() == false)
        #expect(!failed.transport.written.contains { $0["method"] == "account/login/cancel" })
    }

    /// Only a few early ends are kept. Past that one is dropped, and the sign-in then ends
    /// by its time limit: never by guessing.
    @Test func earlyEndsAreKeptOnlyUpToABound() async throws {
        let clock = CodexClock()
        let others = (0..<CodexLoginFlow.maxEarly).map { JSONValue.object(["loginId": .string("other-\($0)"), "success": true]) }
        let flow = try await early(others + [["loginId": .string(Self.login), "success": true]], clock: clock)
        clock.advance(by: 601)
        #expect(await flow.completed() == false)
        #expect(flow.transport.written.last?["method"] == "account/login/cancel")
    }

    /// After the start returned, the end is read with the login known, and logged. The ends
    /// are fed only then, so this never depends on which is read first.
    @Test(arguments: [true, false]) func anEndReadAfterTheStartCounts(success: Bool) async throws {
        let log = CodexLog()
        let flow = try await early([], log: log)
        flow.transport.feed(["method": "account/login/completed", "params": ["loginId": "another", "success": true]])
        flow.transport.feed(["method": "account/login/completed", "params": ["loginId": .string(Self.login), "success": .bool(success)]])
        #expect(await flow.completed() == success)
        #expect(log.lines == ["codex login: " + (success ? "completed" : "failed")])
    }

    @Test func theProcessEndingEndsTheWait() async throws {
        let flow = try await begin(Self.start + [.exit(1, stderr: "")])
        #expect(await flow.completed() == false)
        #expect(methods(flow.transport) == ["initialize", "initialized", "account/login/start"])
    }

    /// The user never finished in the browser: the sign-in is cancelled and the process stopped.
    @Test func aSignInThatDoesNotEndInTimeIsCancelled() async throws {
        let clock = CodexClock()
        let onTheClock = try await begin(Self.start, clock: clock)
        clock.advance(by: 601)
        #expect(await onTheClock.completed() == false)
        #expect(methods(onTheClock.transport).last == "account/login/cancel")
        #expect(onTheClock.transport.written.last?["params"] == ["loginId": .string(Self.login)])
        #expect(onTheClock.transport.stopCalls == 1)
        // A clock that stands still does not hold the wait: real time bounds it too.
        let inRealTime = try await begin(Self.start, loginTimeout: .milliseconds(60))
        #expect(await inRealTime.completed() == false)
        #expect(methods(inRealTime.transport).last == "account/login/cancel")
    }

    /// A cancel that cannot be written is said in the log, and the process is stopped all the same.
    @Test func aCancelThatCannotBeWrittenIsLogged() async throws {
        let transport = CodexRefusingTransport(AgentScript(steps: Self.start))
        let clock = CodexClock()
        let log = CodexLog()
        let login = try await CodexLogin.start(transport: transport, clock: { clock.read() }, log: { log.add($0) })
        transport.refuse { _ in .writeFailed(errno: EPIPE) }
        clock.advance(by: 601)
        #expect(await login.completed() == false)
        #expect(log.lines == ["codex login: timed out", "codex login: cancel not written: not running"])
        #expect(transport.inner.stopCalls == 1)
    }

    @Test func aFlowThatNeverStartedNeverSucceeded() async {
        let transport = ScriptedTransport(AgentScript(steps: []))
        let flow = CodexLoginFlow(
            transport: transport, clock: { CodexMapping.t0 }, requestTimeout: .seconds(1), loginTimeout: .seconds(1), log: { _ in })
        #expect(await flow.completed() == false)
        #expect(transport.written.isEmpty)
    }

    // MARK: Starts that must fail

    @Test func aStartThatCannotBeTrustedIsRefusedAndTheProcessStopped() async {
        let hello = Self.fixture[1]
        let ask = Array(Self.fixture.prefix(5))
        let cases: [([AgentScript.Step], AgentFailure)] = [
            ([hello, S.reply(["userAgent": "octopod/0.180.0"])], .versionUnsupported(found: "0.180.0", supported: CodexVersionGate.supported)),
            ([hello, S.reply([:])], .versionUnsupported(found: "unknown", supported: CodexVersionGate.supported)),
            ([hello, S.error(-32_600, "secret")], .refused("rpc error -32600")),
            (ask + [S.reply(["type": "apiKey"])], .handshakeFailed("login reply")),
            (ask + [S.reply(["type": "chatgpt", "authUrl": .string(Self.url)])], .handshakeFailed("login reply")),
            (ask + [S.reply(["type": "chatgpt", "loginId": "", "authUrl": .string(Self.url)])], .handshakeFailed("login reply")),
            (ask + [S.reply(["type": "chatgpt", "loginId": "l", "authUrl": "http://auth.example/x"])], .handshakeFailed("login reply")),
            (ask + [S.reply(["type": "chatgpt", "loginId": "l", "authUrl": "https://u:p\u{40}auth.example/x"])], .handshakeFailed("login reply")),
            (ask + [S.reply(["type": "chatgptDeviceCode", "loginId": "l", "verificationUrl": .string(Self.url)])], .handshakeFailed("login reply")),
            ([hello, .exit(1, stderr: "")], .notRunning),
        ]
        for (steps, expected) in cases {
            let (thrown, transport) = await failure(steps)
            #expect(thrown == expected)
            #expect(transport.stopCalls == 1)
            #expect(!methods(transport).contains("account/login/cancel"))
        }
    }

    @Test func aProcessThatCannotBeSpawnedIsALaunchFailure() async {
        let transport = ScriptedTransport(AgentScript(steps: []), startFailure: .spawnFailed(errno: ENOENT))
        await #expect(throws: AgentFailure.launchFailed("spawn")) {
            _ = try await CodexLogin.start(transport: transport, clock: { CodexMapping.t0 }, log: { _ in })
        }
        #expect(transport.stopCalls == 0)
    }

    @Test func aRequestThatIsNeverAnsweredTimesOut() async {
        let silent = [Self.fixture[1]]
        // On the injected clock…
        let (onTheClock, first) = await failure(silent, clock: CodexClock(step: 100))
        #expect(onTheClock == .timedOut("initialize"))
        #expect(first.stopCalls == 1)
        // …and in real time, when that clock stands still.
        let (inRealTime, _) = await failure(silent, requestTimeout: .milliseconds(60))
        #expect(inRealTime == .timedOut("initialize"))
    }

    @Test func aWriteThatFailsOrNeverReturnsEndsTheStart() async {
        let refusing = CodexRefusingTransport(AgentScript(steps: Self.fixture))
        refusing.refuse { _ in .writeFailed(errno: EPIPE) }
        await #expect(throws: AgentFailure.notRunning) {
            _ = try await CodexLogin.start(transport: refusing, clock: { CodexMapping.t0 }, log: { _ in })
        }
        #expect(refusing.inner.stopCalls == 1)
        let hanging = CodexRefusingTransport(AgentScript(steps: Self.fixture))
        hanging.hang { _ in true }
        await #expect(throws: AgentFailure.timedOut("write")) {
            _ = try await CodexLogin.start(transport: hanging, clock: { CodexMapping.t0 }, requestTimeout: .milliseconds(60), log: { _ in })
        }
        #expect(hanging.inner.stopCalls == 1)
    }

    /// Lines that are not for the sign-in change nothing: garbage, other notifications, an
    /// answer nobody asked for, an error without an id.
    @Test func otherLinesAreSkipped() async throws {
        let noise: [AgentScript.Step] = [
            .sendRaw("not json", delayMs: 0), .oversized(bytes: 9 << 20, delayMs: 0), S.note("account/updated", ["authMode": "chatgpt"]),
            .send(["id": 99, "result": [:]], delayMs: 0), .send(["id": "text", "result": [:]], delayMs: 0),
            .send(["error": ["code": -1, "message": "x"]], delayMs: 0), .send(["id": 98, "error": ["code": -1, "message": "x"]], delayMs: 0),
            .send(["id": 5, "method": "item/tool/requestUserInput", "params": [:]], delayMs: 0),
        ]
        let flow = try await begin(Self.start + noise + [Self.completed(.string(Self.login))])
        #expect(await flow.completed())
        #expect(methods(flow.transport) == ["initialize", "initialized", "account/login/start"])
    }
}
