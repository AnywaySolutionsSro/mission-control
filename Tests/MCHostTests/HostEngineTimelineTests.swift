import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// An engine whose timeline reads `dir`'s transcript for every session.
private func withTimelineEngine(
    servers: Bool = false,
    _ body: (EngineHarness, TranscriptDir, TimelineService) async throws -> Void
) async throws {
    let dir = try TranscriptDir()
    let service = manualService(dir)
    let harness = try EngineHarness(timeline: service)
    defer {
        harness.cleanup()
        dir.cleanup()
    }
    guard servers else { return try await body(harness, dir, service) }
    let control = try ControlServer(engine: harness.engine, path: harness.paths.controlSocket.path)
    try control.start()
    defer { control.stop() }
    try await body(harness, dir, service)
}

/// The ids of the items in every timeline message an outbox was sent, in order.
private func batches(_ messages: [ServerMessage]) -> [[String]] {
    messages.compactMap { message in
        guard case .timeline(_, let items, _) = message else { return nil }
        return items.map(\.id)
    }
}

@Suite struct HostEngineTimelineTests {
    @Test func aWatchIsAnsweredThroughTheClient() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            try dir.append("a hello\n")
            let client = OutboxRecorder()
            defer { client.stop() }
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox) == [])
            #expect(await client.waitFor { batches($0) == [["a"]] })
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "s-1"), client: client.outbox) == [])
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func watchErrors() async throws {
        try await withTimelineEngine { h, _, _ in
            let client = ClientOutbox()
            #expect(await h.engine.handle(.watchTimeline(sessionId: "nope", after: nil), client: client)
                == [.error("timeline of an unknown session")])
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil)) == [.error("timeline not available")])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "s-1")) == [.error("timeline not available")])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "nope"), client: client) == [])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client)
                == [.error("timeline store failure")])
        }
    }

    @Test func retiringASessionEndsItsTimeline() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            let client = OutboxRecorder()
            defer { client.stop() }
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox)
            #expect(await client.waitFor { $0.count == 1 })
            #expect(await h.engine.handle(.retire(sessionId: "s-1")) == [])
            try dir.append("a late\n")
            await service.tick("s-1")
            // A push that was sent would arrive well within this.
            try await Task.sleep(for: .milliseconds(50))
            #expect(client.messages.count == 1)
            #expect(await service.itemCount("s-1") == nil)
        }
    }

    @Test func aGoneClientIsForgotten() async throws {
        try await withTimelineEngine { h, _, service in
            try h.addSession()
            let client = ClientOutbox()
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client)
            #expect(await service.watcherCount("s-1") == 1)
            await h.engine.clientGone(client.id)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aMovedTranscriptIsFollowedWhenValid() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            let client = OutboxRecorder()
            defer { client.stop() }
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), client: client.outbox)
            let next = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
            try dir.append("x fresh\n", to: next)
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: next.path))
            await service.tick("s-1")
            #expect(await client.waitFor { batches($0).last == ["x"] })
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: "/etc/passwd") == false)
            #expect(await h.engine.transcriptMoved(sessionId: "nope", path: next.path) == false)
        }
    }

    @Test func noMovesWithoutATimeline() async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: "/x/y.jsonl") == false)
            await h.engine.clientGone(UUID())
        }
    }

    /// N2: a client that announced `lineParts` gets a long line in pieces of at most 32 KiB,
    /// and a client that reads appends is paced and sent appends (`timelineClient`).
    @Test(.timeLimit(.minutes(1))) func aClientThatJoinsPiecesGetsALongAnswerInPieces() async throws {
        try await withTimelineEngine(servers: true) { h, dir, _ in
            try h.addSession()
            let long = String(repeating: "word ", count: 20_000)
            try dir.append("a \(long)\n")
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.hello(cursor: nil, features: ClientFeature.announced), on: connection)
            try await send(ClientMessage.watchTimeline(sessionId: "s-1", after: nil), on: connection)
            var assembler = LineAssembler()
            var pieces = 0
            var answer: ServerMessage?
            while answer == nil {
                let message = try await readMessage(ServerMessage.self, from: connection)
                guard case .linePart(let id, let index, let last, let text) = message else { continue }
                pieces += 1
                if let line = try assembler.take(id: id, index: index, last: last, text: text) {
                    answer = try LineCodec.decode(ServerMessage.self, from: line)
                }
            }
            #expect(pieces > 3)
            guard case .timeline("s-1", let items, true)? = answer else {
                Issue.record("unexpected \(String(describing: answer))")
                return
            }
            #expect(items.map(\.id) == ["a"])
            await connection.close()
        }
    }

    @Test func theClientsFeaturesDecideAppendsAndPacing() {
        let outbox = ClientOutbox()
        #expect(outbox.timelineClient.appends == false)
        #expect(outbox.timelineClient.pacing == .slow)
        outbox.setFeatures([.timelineAppend])
        outbox.notePushBacklog(5)
        let client = outbox.timelineClient
        #expect(client.appends)
        #expect(client.pacing == .adaptive)
        #expect(client.backlog() == 5)
        #expect(outbox.backlog == 5)
    }

    @Test func pushesReachOnlyTheWatchingConnection() async throws {
        try await withTimelineEngine(servers: true) { h, dir, service in
            try h.addSession()
            try dir.append("a first\n")
            let watching = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            let other = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.watchTimeline(sessionId: "s-1", after: nil), on: watching)
            let answer = try await readMessage(ServerMessage.self, from: watching)
            guard case .timeline("s-1", let items, true) = answer else {
                Issue.record("unexpected \(String(describing: answer))")
                return
            }
            #expect(items.map(\.id) == ["a"])
            try dir.append("b second\n")
            await service.tick("s-1")
            let push = try await readMessage(ServerMessage.self, from: watching)
            guard case .timeline(_, let pushed, false) = push else {
                Issue.record("unexpected \(String(describing: push))")
                return
            }
            #expect(pushed.map(\.id) == ["b"])
            // The other connection got nothing: its next reply is the one it asks for.
            try await send(ClientMessage.unwatchTimeline(sessionId: "s-1"), on: other)
            try await send(ClientMessage.listProjects, on: other)
            #expect(try await readMessage(ServerMessage.self, from: other) == .projects([ProjectInfo(name: "demo", path: h.projectPath)]))
            await watching.close()
            #expect(await eventually { await service.watcherCount("s-1") == 0 })
            await other.close()
        }
    }

    /// A client that falls behind its outbox is disconnected, so it starts again from a
    /// snapshot instead of missing a push.
    @Test func aClientThatFallsBehindIsCutOff() async throws {
        let outbox = ClientOutbox(buffer: 2)
        #expect(outbox.send(.error("1")))
        #expect(outbox.send(.error("2")))
        #expect(outbox.send(.error("3")) == false)
        #expect(outbox.timelineClient.deliver(.error("4")) == false)
        #expect(outbox.timelineClient.id == outbox.id)
        var received: [ServerMessage] = []
        for await message in outbox.messages { received.append(message) }
        #expect(received == [.error("1"), .error("2")])
    }

    @Test func pushesAfterTheConnectionEndedAreRefused() {
        let outbox = ClientOutbox()
        outbox.finish()
        #expect(outbox.send(.error("late")) == false)
        #expect(outbox.timelineClient.deliver(.error("late")) == false)
    }
}
