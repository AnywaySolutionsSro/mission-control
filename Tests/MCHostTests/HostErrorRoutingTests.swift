import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// OLD3: the host gives each error the subject of the request it answers and a stable code,
/// and sends that form only to a client that announced it can read it.
@Suite(.timeLimit(.minutes(2))) struct HostErrorRoutingTests {
    // MARK: Subject and code

    @Test func anErrorReplyNamesTheRequestItAnswers() {
        let request = ClientMessage.setSessionMode(sessionId: "s-1", mode: .plan)
        let reply = ServerMessage.error("unknown session").answering(request)
        #expect(reply == .failure(HostError(
            .unknownSession, message: "unknown session",
            subject: HostErrorSubject(request: "setSessionMode", sessionId: "s-1"))))
    }

    @Test func otherRepliesAreUnchanged() {
        let request = ClientMessage.listProjects
        #expect(ServerMessage.projects([]).answering(request) == .projects([]))
        let named = ServerMessage.failure(HostError(.failed, message: "m", subject: HostErrorSubject(path: "/p")))
        #expect(named.answering(request) == named)
    }

    /// Review round 1: a handler's own `failure` without a subject gets its request's.
    @Test func aHandlersFailureWithoutASubjectGetsTheRequests() {
        let request = ClientMessage.interrupt(sessionId: "s-1")
        let reply = ServerMessage.failure(HostError(.busy, message: "m")).answering(request)
        #expect(reply == .failure(HostError(.busy, message: "m", subject: HostErrorSubject(request: "interrupt", sessionId: "s-1"))))
    }

    @Test(arguments: [
        ("unknown session", HostErrorCode.unknownSession),
        (HostEngine.timelineUnknownSession, .unknownSession),
        ("unknown project", .unknownProject),
        ("unknown idea", .unknownItem),
        ("store failure", .storeFailure),
        (HostEngine.timelineUnavailable, .unavailable),
        (ControlServer.tooManyRequests, .busy),
        (ControlServer.unsupportedMessage, .unsupported),
        ("invalid characters", .invalid),
        ("tmux failed", .failed),
        ("the project has no logo: /p", .notFound),
        ("supervisor: the API could not be reached", .failed),
        ("could not start session in a worktree", .failed),
        ("That folder is not allowed.", .refused),
        ("", .refused),
    ])
    func theHostsOwnTextsHaveStableCodes(_ text: String, _ code: HostErrorCode) {
        #expect(HostErrorCode(hostText: text) == code)
    }

    // MARK: One form per client

    @Test func aClientThatReadsStructuredErrorsGetsOnlyThose() {
        let plain = ServerMessage.error("store failure").forClient(structuredErrors: true)
        #expect(plain == .failure(HostError(.storeFailure, message: "store failure")))
        let failure = ServerMessage.failure(HostError(.busy, message: "b"))
        #expect(failure.forClient(structuredErrors: true) == failure)
    }

    @Test func anOlderClientGetsOnlyText() {
        let failure = ServerMessage.failure(HostError(.busy, message: "b", subject: HostErrorSubject(sessionId: "s")))
        #expect(failure.forClient(structuredErrors: false) == .error("b"))
        #expect(ServerMessage.error("e").forClient(structuredErrors: false) == .error("e"))
        #expect(ServerMessage.projects([]).forClient(structuredErrors: false) == .projects([]))
    }

    @Test func theWriterSendsTextUntilTheClientAnnouncedStructuredErrors() async {
        let recorder = WriteRecorder()
        let writer = ClientWriter(write: recorder.write, log: { _ in }, pushBacklog: { _ in })
        let running = Task { await writer.run() }
        let failure = HostError(.unknownSession, message: "unknown session", subject: HostErrorSubject(sessionId: "s"))
        #expect(await writer.send(.failure(failure)))
        await writer.useStructuredErrors()
        #expect(await writer.send(.failure(failure)))
        #expect(await writer.offer(.error("tmux failed")))
        // `finish` drops what is still queued: the three are written first.
        #expect(await eventually { recorder.messages.count == 3 })
        await writer.finish(with: .error(ClientWriter.outOfStep))
        await running.value
        #expect(recorder.messages == [
            .error("unknown session"), .failure(failure), .failure(HostError(.failed, message: "tmux failed")),
            .failure(HostError(.refused, message: ClientWriter.outOfStep)),
        ])
    }

    // MARK: Over the socket (the handshake)

    @Test func aClientThatAnnouncesItGetsTheSubject() async throws {
        try await withControl { h in
            let client = try await connect(h, features: ClientFeature.announced)
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            let reply = try await readMessage(ServerMessage.self, from: client)
            #expect(reply == .failure(HostError(
                .unknownSession, message: "unknown session",
                subject: HostErrorSubject(request: "interrupt", sessionId: "nope"))))
            await client.close()
        }
    }

    @Test func aClientThatDoesNotGetsText() async throws {
        try await withControl { h in
            for features: [String]? in [nil, [], ["warp"]] {
                let client = try await connect(h, features: features)
                try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
                #expect(try await readMessage(ServerMessage.self, from: client) == .error("unknown session"))
                await client.close()
            }
        }
    }

    @Test func beforeItsHelloAClientGetsText() async throws {
        try await withControl { h in
            let client = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("unknown session"))
            await client.close()
        }
    }

    /// Review round 1: the logo fetch's "no logo" and a panel request's "unknown session"
    /// arrive with their code and subject, so the client can stay quiet about them.
    @Test func aMissingLogoAndAGoneSessionArriveTargeted() async throws {
        try await withControl { h in
            let client = try await connect(h, features: ClientFeature.announced)
            try await send(ClientMessage.fetchProjectLogo(projectPath: h.projectPath), on: client)
            let logo = try await readMessage(ServerMessage.self, from: client)
            #expect(logo == .failure(HostError(
                .notFound, message: "\(HostErrorText.noLogo): \(h.projectPath)",
                subject: HostErrorSubject(request: "fetchProjectLogo", path: h.projectPath))))
            try await send(ClientMessage.listChanges(sessionId: "gone", base: .head), on: client)
            let gone = try await readMessage(ServerMessage.self, from: client)
            #expect(gone == .failure(HostError(
                .unknownSession, message: HostErrorText.unknownSession,
                subject: HostErrorSubject(request: "listChanges", sessionId: "gone"))))
            await client.close()
        }
    }

    @Test func aHostSnapshotAnnouncesIt() async throws {
        try await withControl { h in
            let client = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.hello(cursor: nil, features: ClientFeature.announced), on: client)
            let line = try #require(try await client.readLine())
            #expect(HostFeature.announced(in: line)?.contains(.structuredErrors) == true)
            await client.close()
        }
    }

    private func withControl(_ body: (EngineHarness) async throws -> Void) async throws {
        let harness = try EngineHarness()
        let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path)
        try control.start()
        defer {
            control.stop()
            harness.cleanup()
        }
        try await body(harness)
    }

    private func connect(_ h: EngineHarness, features: [String]?) async throws -> LineConnection {
        let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
        try await send(ClientMessage.hello(cursor: nil, features: features), on: connection)
        let first = try await readMessage(ServerMessage.self, from: connection)
        #expect(first?.hostEvent?.isSnapshot == true)
        // A client that reads every agent's usage hears it right after the snapshot (USG1).
        if ClientFeature.named(in: features).contains(.agentUsage) {
            #expect(try await readMessage(ServerMessage.self, from: connection) == .agentUsage([]))
        }
        return connection
    }
}
