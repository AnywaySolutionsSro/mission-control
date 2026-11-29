import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// An engine harness plus running control and hook servers on its temporary root.
private func withServers(
    gracePeriod: Duration = .seconds(30),
    firstLineTimeout: Duration = HookIntake.defaultFirstLineTimeout,
    silentClientTimeout: Duration = ControlServer.silentClientTimeout,
    _ body: (EngineHarness) async throws -> Void
) async throws {
    let harness = try EngineHarness(gracePeriod: gracePeriod)
    let control = try ControlServer(
        engine: harness.engine, path: harness.paths.controlSocket.path, silentClientTimeout: silentClientTimeout)
    let hooks = try HookIntake(
        engine: harness.engine, path: harness.paths.hookSocket.path, firstLineTimeout: firstLineTimeout)
    try control.start()
    try hooks.start()
    defer {
        control.stop()
        hooks.stop()
        harness.cleanup()
    }
    try await body(harness)
}

private func connectControl(_ h: EngineHarness, hello: Bool = true) async throws -> LineConnection {
    let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
    if hello {
        try await send(ClientMessage.hello(cursor: nil), on: connection)
        let first = try await readMessage(ServerMessage.self, from: connection)
        #expect(first?.hostEvent?.isSnapshot == true)
    }
    return connection
}

private func connectHook(_ h: EngineHarness, _ envelope: HookEnvelope) async throws -> LineConnection {
    let connection = try await UnixSocketClient.connect(path: h.paths.hookSocket.path)
    try await send(envelope, on: connection)
    return connection
}

@Suite struct ControlServerTests {
    @Test func helloStartsWithASnapshotThenStreamsEvents() async throws {
        try await withServers { h in
            try h.addSession()
            let client = try await connectControl(h)
            _ = await h.engine.handleHook(h.event(.stop))
            let next = try await readMessage(ServerMessage.self, from: client)
            #expect(next?.hostEvent?.updatedSession?.status == .idle)
            await client.close()
        }
    }

    @Test func repliesGoToTheRequester() async throws {
        try await withServers { h in
            let client = try await connectControl(h, hello: false)
            try await send(ClientMessage.listProjects, on: client)
            let reply = try await readMessage(ServerMessage.self, from: client)
            #expect(reply == .projects([ProjectInfo(name: "demo", path: h.projectPath)]))
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("unknown session"))
            await client.close()
        }
    }

    @Test func aSecondHelloIsRefused() async throws {
        try await withServers { h in
            let client = try await connectControl(h)
            try await send(ClientMessage.hello(cursor: 4), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("already subscribed"))
            await client.close()
        }
    }

    /// A newer client's command, review target or mention kind inside a message this host
    /// knows: the command is refused, the mention is dropped, and the link stays.
    @Test func aNewerClientsNestedValuesNeverEndTheLink() async throws {
        try await withServers { h in
            let client = try await connectControl(h)
            let lines = [
                #"{"runCommand":{"sessionId":"s-1","command":{"teleport":{"to":"mars"}}}}"#,
                #"{"runCommand":{"sessionId":"s-1","command":{"review":{"_0":{"pullRequest":{"_0":"7"}}}}}}"#,
                #"{"runCommand":{"sessionId":"s-1","command":{"rewindFiles":{"itemId":7}}}}"#,
            ]
            for line in lines {
                try await client.write(Data((line + "\n").utf8))
                #expect(try await readMessage(ServerMessage.self, from: client) == .error("unsupported command"))
            }
            let text = #"{"sendText":{"sessionId":"nope","text":"hi","mentions":[{"kind":"hologram","name":"x"}]}}"#
            try await client.write(Data((text + "\n").utf8))
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("unknown session"))
            try await send(ClientMessage.ping(nonce: 7), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .pong(nonce: 7))
            await client.close()
        }
    }

    @Test func aNewerClientsUnknownMessageIsAnsweredAndTheLinkStays() async throws {
        try await withServers { h in
            let client = try await connectControl(h)
            try await client.write(Data((#"{"teleport":{"to":"mars"}}"# + "\n").utf8))
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("unsupported message"))
            try await send(ClientMessage.ping(nonce: 7), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .pong(nonce: 7))
            await client.close()
        }
    }

    @Test(arguments: ["not json", #"{"bogus":{},"other":{}}"#, "{}", #"{"decide":{"id":"x"}}"#])
    func anInvalidLineGetsAnErrorAndCloses(_ line: String) async throws {
        try await withServers { h in
            let client = try await connectControl(h)
            try await client.write(Data((line + "\n").utf8))
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("invalid message"))
            #expect(try await readMessage(ServerMessage.self, from: client) == nil)
        }
    }

    @Test func aSubscriptionThatCannotStartClosesTheConnection() async throws {
        try await withServers { h in
            try h.breakTable("events")
            let client = try await connectControl(h, hello: false)
            try await send(ClientMessage.hello(cursor: nil), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == nil)
        }
    }

    /// Audit finding 2: the read loop used to wait for each reply to be written, so a ping
    /// sent behind large replies was not even read until the client had taken them all.
    /// Now it is read at once and its pong overtakes the replies still queued.
    @Test func aPingIsAnsweredAheadOfLargeRepliesTheClientHasNotRead() async throws {
        try await withServers { h in
            // Enough projects that one reply is far larger than the socket's buffers.
            let projects = URL(fileURLWithPath: h.projectPath).deletingLastPathComponent()
            for index in 0..<1_500 {
                let git = projects.appendingPathComponent("project-with-a-long-name-\(index)/.git")
                try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            }
            let client = try await connectControl(h, hello: false)
            for _ in 1...3 { try await send(ClientMessage.listProjects, on: client) }
            try await Task.sleep(for: .milliseconds(300))
            try await send(ClientMessage.ping(nonce: 42), on: client)
            try await Task.sleep(for: .milliseconds(100))

            var order: [String] = []
            while order.count < 4 {
                switch try await readMessage(ServerMessage.self, from: client) {
                case .projects?: order.append("projects")
                case .pong(42)?: order.append("pong")
                default: Issue.record("unexpected message")
                }
            }
            // Only the reply already on its way may come before the pong.
            #expect(order.firstIndex(of: "pong").map { $0 <= 1 } == true, "\(order)")
            await client.close()
        }
    }

    /// Audit finding 10: a laptop that slept without closing left its connection on the
    /// host for good. A client that pings and then goes silent is dropped.
    @Test func aPingingClientThatGoesSilentIsDropped() async throws {
        try await withServers(silentClientTimeout: .milliseconds(200)) { h in
            let client = try await connectControl(h)
            #expect(await eventually { await h.engine.subscriberCount == 1 })
            try await send(ClientMessage.ping(nonce: 1), on: client)
            try await send(ClientMessage.ping(nonce: 2), on: client)
            _ = try await readUntil(client) { $0 == .pong(nonce: 2) }
            #expect(try await readMessage(ServerMessage.self, from: client) == nil)
            #expect(await eventually { await h.engine.subscriberCount == 0 })
        }
    }

    /// A client that never pinged (an older one) is never timed out.
    @Test func aClientThatNeverPingedMayStaySilent() async throws {
        try await withServers(silentClientTimeout: .milliseconds(50)) { h in
            let client = try await connectControl(h)
            try await Task.sleep(for: .milliseconds(250))
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error("unknown session"))
            await client.close()
        }
    }

    @Test func aRefusedOfferDoesNotStopTheConnection() async throws {
        try await withServers { h in
            let client = try await connectControl(h, hello: false)
            try await send(ClientMessage.unwatchHealth, on: client)
            try await send(ClientMessage.watchHealth, on: client)
            #expect(try await readMessage(ServerMessage.self, from: client) == .error(HealthWatch.unavailable))
            await client.close()
        }
    }

    /// Review Focus #5 end to end: two clients decide at once; one verdict reaches the hook
    /// and both clients see the same single resolution.
    @Test func twoClientsDecideOneHookAnswer() async throws {
        try await withServers { h in
            try h.addSession()
            let studio = try await connectControl(h)
            let laptop = try await connectControl(h)
            let envelope = h.permission()
            let hook = try await connectHook(h, envelope)
            let created = try await readUntil(studio) { $0.hostEvent?.createdDecision != nil }
            let record = try #require(created.hostEvent?.createdDecision)
            _ = try await readUntil(laptop) { $0.hostEvent?.createdDecision != nil }

            try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil), on: studio)
            try await send(ClientMessage.decide(id: record.id, verdict: .deny, message: nil), on: laptop)

            let reply = try #require(try await readMessage(HookReply.self, from: hook))
            #expect(reply.requestId == envelope.requestId)
            let winner: DecisionStatus = reply.verdict == .allow ? .allowed : .denied
            for client in [studio, laptop] {
                let resolved = try await readUntil(client) { $0.hostEvent?.resolvedDecision != nil }
                #expect(resolved.hostEvent?.resolvedDecision?.status == winner)
            }
            // The losing client also got the current record directly; never a second verdict.
            #expect(try h.store.decision(requestId: envelope.requestId.uuidString)?.status == winner)
            await studio.close()
            await laptop.close()
        }
    }

    @Test func aRuleAllowedHookIsAnsweredAtOnce() async throws {
        try await withServers { h in
            try h.addSession()
            let envelope = h.permission(tool: "Read", input: .object(["file_path": .string("/usr/include/stdio.h")]))
            let hook = try await connectHook(h, envelope)
            let reply = try #require(try await readMessage(HookReply.self, from: hook))
            #expect(reply.verdict == .allow)
            #expect(reply.requestId == envelope.requestId)
            #expect(try await readMessage(HookReply.self, from: hook) == nil)
        }
    }

    /// A hook that goes away (answered in the terminal) expires after the grace period.
    @Test func aVanishedHookExpiresItsDecision() async throws {
        try await withServers(gracePeriod: .milliseconds(100)) { h in
            try h.addSession()
            let client = try await connectControl(h)
            let hook = try await connectHook(h, h.permission())
            _ = try await readUntil(client) { $0.hostEvent?.createdDecision != nil }
            await hook.close()
            let resolved = try await readUntil(client) { $0.hostEvent?.resolvedDecision != nil }
            #expect(resolved.hostEvent?.resolvedDecision?.status == .expired)
            await client.close()
        }
    }

    /// Review Focus #1 over the socket: the hook reconnects with the same requestId.
    @Test func aReconnectedHookGetsTheDecision() async throws {
        try await withServers { h in
            try h.addSession()
            let client = try await connectControl(h)
            let envelope = h.permission()
            let first = try await connectHook(h, envelope)
            let created = try await readUntil(client) { $0.hostEvent?.createdDecision != nil }
            let record = try #require(created.hostEvent?.createdDecision)
            await first.close()
            let second = try await connectHook(h, envelope)
            #expect(await eventually { await h.engine.waiterCount(for: record.id) == 1 })
            try await send(ClientMessage.decide(id: record.id, verdict: .deny, message: "no"), on: client)
            let reply = try #require(try await readMessage(HookReply.self, from: second))
            #expect(reply.verdict == .deny)
            #expect(reply.message == "no")
            await client.close()
        }
    }

    @Test func fireAndForgetHooksGetNoReply() async throws {
        try await withServers { h in
            try h.addSession()
            let hook = try await connectHook(h, h.event(.stop))
            #expect(try await readMessage(HookReply.self, from: hook) == nil)
            #expect(try h.session()?.status == .idle)
        }
    }

    @Test func garbageOnTheHookSocketIsDropped() async throws {
        try await withServers { h in
            let hook = try await UnixSocketClient.connect(path: h.paths.hookSocket.path)
            try await hook.write(Data("{\"kind\":\"nope\"}\n".utf8))
            #expect(try await readMessage(HookReply.self, from: hook) == nil)
        }
    }

    @Test func hookSocketAllowsManyWaitingHooks() {
        #expect(HookIntake.maxConnections == 256)
        #expect(HookIntake.defaultFirstLineTimeout == .seconds(5))
    }

    /// M3: a hook connection must send its envelope promptly or it is closed.
    @Test func aSilentHookConnectionIsClosed() async throws {
        try await withServers(firstLineTimeout: .milliseconds(200)) { h in
            let hook = try await UnixSocketClient.connect(path: h.paths.hookSocket.path)
            let started = ContinuousClock.now
            #expect(try await readMessage(HookReply.self, from: hook, timeout: .seconds(5)) == nil)
            #expect(ContinuousClock.now - started < .seconds(3))
        }
    }

    /// M3: the first-line timer does not apply once the envelope has arrived.
    @Test func aWaitingHookOutlivesTheFirstLineTimeout() async throws {
        try await withServers(firstLineTimeout: .milliseconds(100)) { h in
            try h.addSession()
            let client = try await connectControl(h)
            let hook = try await connectHook(h, h.permission())
            let created = try await readUntil(client) { $0.hostEvent?.createdDecision != nil }
            let record = try #require(created.hostEvent?.createdDecision)
            try await Task.sleep(for: .milliseconds(400))
            try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil), on: client)
            #expect(try await readMessage(HookReply.self, from: hook)?.verdict == .allow)
            await client.close()
        }
    }

    /// I2: a snapshot whose details are too large still reaches the client, shrunk.
    @Test func anOversizedSnapshotIsShrunkNotDropped() async throws {
        try await withServers { h in
            for record in hostileRecords(count: 300, at: h.clock.now) {
                try h.store.insert(record)
            }
            let client = try await connectControl(h, hello: false)
            try await send(ClientMessage.hello(cursor: nil), on: client)
            let first = try #require(try await readMessage(ServerMessage.self, from: client))
            guard case .event(_, .snapshot(_, let pending, _, _)) = first else {
                Issue.record("expected a snapshot")
                return
            }
            #expect(pending.count == HostEngine.maxSnapshotPending)
            #expect(pending.allSatisfy { $0.detail.utf8.count == ControlServer.shrunkDetailBytes && $0.detail.hasSuffix("…") })
            await client.close()
        }
    }
}

/// Pending decisions whose 4 KiB details are control characters, each of which JSON
/// escapes to six bytes.
private func hostileRecords(count: Int, at date: Date) -> [DecisionRecord] {
    (0..<count).map { index in
        DecisionRecord(
            id: UUID(), sessionId: "s-1", requestId: "r-\(index)", toolName: "Bash", headline: "h",
            detail: String(repeating: "\u{1}", count: Headline.maxDetailBytes), status: .pending,
            decidedBy: nil, reason: nil, createdAt: date.addingTimeInterval(Double(index)), decidedAt: nil)
    }
}

@Suite struct ControlServerEncodingTests {
    @Test func aSingleEventAtTheDetailCapFitsUnchanged() throws {
        let record = try #require(hostileRecords(count: 1, at: Date()).first)
        let message = ServerMessage.event(seq: 1, .decisionCreated(record))
        let data = try #require(ControlServer.encode(message))
        #expect(data.count <= LineCodec.maxLineBytes)
        #expect(data == (try LineCodec.encode(message)))
        #expect(!record.detailTruncated)
    }

    @Test func detailsAreShortenedWhenTheLineIsTooLarge() throws {
        let pending = hostileRecords(count: 200, at: Date())
        let message = ServerMessage.event(seq: 9, .snapshot(sessions: [], pending: pending))
        #expect(throws: LineCodecError.tooLarge) { try LineCodec.encode(message) }
        let data = try #require(ControlServer.encode(message))
        #expect(data.count <= LineCodec.maxLineBytes)
        guard case .event(9, .snapshot(_, let shrunk, _, _)) = try LineCodec.decode(ServerMessage.self, from: data) else {
            Issue.record("expected the snapshot")
            return
        }
        #expect(shrunk.map(\.id) == pending.map(\.id))
        #expect(shrunk.allSatisfy { $0.detail == Headline.truncate(pending[0].detail, maxBytes: ControlServer.shrunkDetailBytes) })
        // F1: a shortened detail is flagged, so the card never offers Approve for it.
        #expect(shrunk.allSatisfy { $0.detailTruncated })
    }

    @Test func detailsAreDroppedWhenShorteningIsNotEnough() throws {
        let pending = hostileRecords(count: 2000, at: Date())
        let message = ServerMessage.event(seq: 3, .snapshot(sessions: [], pending: pending))
        let data = try #require(ControlServer.encode(message))
        #expect(data.count <= LineCodec.maxLineBytes)
        guard case .event(_, .snapshot(_, let dropped, _, _)) = try LineCodec.decode(ServerMessage.self, from: data) else {
            Issue.record("expected the snapshot")
            return
        }
        #expect(dropped.count == 2000)
        #expect(dropped.allSatisfy { $0.detail == ControlServer.droppedDetail })
        #expect(dropped.allSatisfy { $0.detailTruncated })
    }

    @Test(arguments: [HostEvent.decisionCreated, HostEvent.decisionResolved])
    func singleDecisionEventsAreShrunkToo(_ make: @Sendable (DecisionRecord) -> HostEvent) throws {
        let base = try #require(hostileRecords(count: 1, at: Date(timeIntervalSince1970: 1_800_000_000)).first)
        let huge = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName,
            headline: base.headline, detail: String(repeating: "\u{1}", count: 200_000), status: .pending,
            decidedBy: nil, reason: nil, createdAt: base.createdAt, decidedAt: nil)
        let data = try #require(ControlServer.encode(.event(seq: 1, make(huge))))
        let decoded = try LineCodec.decode(ServerMessage.self, from: data)
        #expect(decoded == .event(seq: 1, make(huge.withDetail(Headline.truncate(huge.detail, maxBytes: ControlServer.shrunkDetailBytes)))))
    }

    @Test func messagesWithoutDetailsAreUnchanged() throws {
        let messages: [ServerMessage] = [
            .projects([ProjectInfo(name: "a", path: "/a")]), .error("x"),
            .event(seq: 1, .sessionRemoved(id: "s")),
        ]
        for message in messages {
            #expect(ControlServer.encode(message) == (try LineCodec.encode(message)))
        }
        #expect(ControlServer.encode(.error(String(repeating: "x", count: LineCodec.maxLineBytes))) == nil)
    }
}
