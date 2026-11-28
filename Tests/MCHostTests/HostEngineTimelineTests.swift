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

@Suite struct HostEngineTimelineTests {
    @Test func aWatchIsAnsweredThroughTheClient() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            try dir.append("a hello\n")
            let client = TimelineRecorder()
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), from: client.client) == [])
            #expect(client.batches.map(\.ids) == [["a"]])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "s-1"), from: client.client) == [])
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func watchErrors() async throws {
        try await withTimelineEngine { h, _, _ in
            let client = TimelineRecorder()
            #expect(await h.engine.handle(.watchTimeline(sessionId: "nope", after: nil), from: client.client)
                == [.error("unknown session")])
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil)) == [.error("timeline not available")])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "s-1")) == [.error("timeline not available")])
            #expect(await h.engine.handle(.unwatchTimeline(sessionId: "nope"), from: client.client) == [])
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), from: client.client)
                == [.error("store failure")])
        }
    }

    @Test func retiringASessionEndsItsTimeline() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            let client = TimelineRecorder()
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), from: client.client)
            #expect(await h.engine.handle(.retire(sessionId: "s-1")) == [])
            try dir.append("a late\n")
            await service.tick("s-1")
            #expect(client.messages.count == 1)
            #expect(await service.itemCount("s-1") == nil)
        }
    }

    @Test func aGoneClientIsForgotten() async throws {
        try await withTimelineEngine { h, _, service in
            try h.addSession()
            let client = TimelineRecorder()
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), from: client.client)
            await h.engine.timelineClientGone(client.id)
            #expect(await service.watcherCount("s-1") == 0)
        }
    }

    @Test func aMovedTranscriptIsFollowedWhenValid() async throws {
        try await withTimelineEngine { h, dir, service in
            try h.addSession()
            let client = TimelineRecorder()
            _ = await h.engine.handle(.watchTimeline(sessionId: "s-1", after: nil), from: client.client)
            let next = dir.project.appendingPathComponent(UUID().uuidString.lowercased() + ".jsonl")
            try dir.append("x fresh\n", to: next)
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: next.path))
            await service.tick("s-1")
            #expect(client.batches.last?.ids == ["x"])
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: "/etc/passwd") == false)
            #expect(await h.engine.transcriptMoved(sessionId: "nope", path: next.path) == false)
        }
    }

    @Test func noMovesWithoutATimeline() async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(await h.engine.transcriptMoved(sessionId: "s-1", path: "/x/y.jsonl") == false)
            await h.engine.timelineClientGone(UUID())
        }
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

    @Test func pushesAfterTheConnectionEndedAreRefused() async throws {
        try await withTimelineEngine(servers: true) { h, _, _ in
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            let pushes = TimelinePushes(connection: connection)
            pushes.finish()
            #expect(pushes.client.deliver(.error("late")) == false)
            await connection.close()
        }
    }
}
