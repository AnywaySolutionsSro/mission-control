import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// An engine harness plus running control and hook servers on its temporary root.
private func withServers(
    gracePeriod: Duration = .seconds(30),
    _ body: (EngineHarness) async throws -> Void
) async throws {
    let harness = try EngineHarness(gracePeriod: gracePeriod)
    let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path)
    let hooks = try HookIntake(engine: harness.engine, path: harness.paths.hookSocket.path)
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

    @Test(arguments: ["not json", #"{"bogus":{}}"#, "{}"])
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

    @Test func sendReportsEncodingAndWriteFailures() async throws {
        try await withServers { h in
            let client = try await connectControl(h, hello: false)
            let huge = ServerMessage.error(String(repeating: "x", count: LineCodec.maxLineBytes))
            #expect(await ControlServer.send(huge, on: client) == false)
            #expect(await ControlServer.send(.error("ok"), on: client))
            await client.close()
            #expect(await ControlServer.send(.error("late"), on: client) == false)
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
            let envelope = h.permission(tool: "Read", input: .object(["file_path": .string("/etc/hosts")]))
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
    }
}
