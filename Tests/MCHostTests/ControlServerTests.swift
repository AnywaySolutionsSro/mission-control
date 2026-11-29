import Foundation
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

/// An engine harness plus running control and hook servers on its temporary root.
private func withServers(
    firstLineTimeout: Duration = HookIntake.defaultFirstLineTimeout,
    limits: ControlServer.Limits = ControlServer.Limits(),
    relay: RelayPeerCheck = .nobody,
    manyProjects: Bool = false,
    _ body: (EngineHarness) async throws -> Void
) async throws {
    let harness = try EngineHarness(alsoProjects: manyProjects ? manyProjectNames : [], agents: StubPool())
    if manyProjects { try addManyProjects(harness) }
    let control = try ControlServer(
        engine: harness.engine, path: harness.paths.controlSocket.path, relay: relay, limits: limits)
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

/// A laptop's connection: `mc-relay` (played by this process) announces it first.
private func connectLaptop(_ h: EngineHarness) async throws -> LineConnection {
    let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
    try await send(ClientMessage.relayHello(address: "100.64.0.9", keyFingerprint: nil), on: connection)
    try await send(ClientMessage.hello(cursor: nil), on: connection)
    let first = try await readMessage(ServerMessage.self, from: connection)
    #expect(first?.hostEvent?.isSnapshot == true)
    return connection
}

/// The next raw line. Waits for the line itself, as `readMessage` does: the timer only ends
/// a read that would hang, so it is generous, and nothing waits for it when the host
/// answers. A timeout always throws `ReadTimeout`, even when a line arrived as it closed the
/// connection; it is never left to surface later as a write on a closed connection.
/// The end of the stream throws `EndOfStream`.
private func rawLine(from connection: LineConnection, timeout: Duration = .seconds(120)) async throws -> Data {
    let timedOut = Mutex(false)
    return try await withThrowingTaskGroup(of: Data?.self) { group in
        group.addTask { try await connection.readLine() }
        group.addTask {
            try await Task.sleep(for: timeout)
            // Marked before the close: the read it unblocks may finish first.
            timedOut.withLock { $0 = true }
            await connection.close()
            throw ReadTimeout()
        }
        defer { group.cancelAll() }
        let line = try await group.next() ?? nil
        if timedOut.withLock({ $0 }) { throw ReadTimeout() }
        guard let line else { throw EndOfStream() }
        return line
    }
}

private struct EndOfStream: Error {}

/// Enough projects that one `projects` reply is far larger than a socket's buffers and a
/// client's window (about 100 KB).
private let manyProjectNames = (0..<900).map { "project-with-a-long-name-\($0)" }

private func addManyProjects(_ h: EngineHarness) throws {
    let projects = URL(fileURLWithPath: h.projectPath).deletingLastPathComponent()
    for name in manyProjectNames {
        try FileManager.default.createDirectory(at: projects.appendingPathComponent(name + "/.git"), withIntermediateDirectories: true)
    }
}

private func limits(_ change: (inout ControlServer.Limits) -> Void) -> ControlServer.Limits {
    var limits = ControlServer.Limits()
    change(&limits)
    return limits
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
        try await withServers(manyProjects: true) { h in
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

    /// Review round 1, finding 1: the read loop is the only way acknowledgements arrive, so
    /// it must never wait for output. Here the window is full (the client has acknowledged
    /// nothing of a large reply) while ten requests are pipelined: a ping is still answered.
    /// Once the client acknowledges, the interactive answer goes ahead of the queued replies.
    /// And when the client leaves, everything it held is released, although slow requests
    /// were still waiting to send.
    @Test func aFullWindowAndPipelinedRequestsNeverStopTheReadLoop() async throws {
        try await withServers(manyProjects: true) { h in
            let client = try await connectControl(h, hello: false)
            var received: Int64 = 0
            // Reads one message and counts its bytes, as a client's `Pinger` does.
            func next() async throws -> ServerMessage {
                let line = try await rawLine(from: client)
                received += Int64(line.count) + 1
                return try LineCodec.decode(ServerMessage.self, from: line)
            }
            try await send(ClientMessage.hello(cursor: nil), on: client)
            #expect(try await next().hostEvent?.isSnapshot == true)
            #expect(await eventually { await h.engine.subscriberCount == 1 })
            // The client acknowledges the snapshot: from here the host keeps a window.
            let first = LinkAck.nonce(received: received, sequence: 1)
            try await send(ClientMessage.ping(nonce: first), on: client)
            while try await next() != .pong(nonce: first) {}

            for _ in 1...10 { try await send(ClientMessage.listProjects, on: client) }
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            try await Task.sleep(for: .milliseconds(200))
            // A stale acknowledgement: the large reply on its way stays unacknowledged.
            let probe = LinkAck.nonce(received: received, sequence: 2)
            try await send(ClientMessage.ping(nonce: probe), on: client)
            var beforeThePong: [ServerMessage] = []
            while true {
                let message = try await next()
                if message == .pong(nonce: probe) { break }
                beforeThePong.append(message)
            }
            // The window is full: nothing but the one large reply that had started.
            #expect(beforeThePong.count <= 3)
            #expect(beforeThePong.filter { if case .projects = $0 { true } else { false } }.count <= 1)

            // The client acknowledges what it read: the interactive answer comes ahead of
            // the nine replies still queued (unless it got out before the large one started).
            var afterTheAck: [ServerMessage] = []
            if !beforeThePong.contains(.error("unknown session")) {
                try await send(ClientMessage.ping(nonce: LinkAck.nonce(received: received, sequence: 3)), on: client)
                while afterTheAck.last != .error("unknown session") {
                    let message = try await next()
                    if case .pong = message { continue }
                    afterTheAck.append(message)
                }
            }
            #expect(afterTheAck.filter { if case .projects = $0 { true } else { false } }.count <= 1)

            await client.close()
            #expect(await eventually { await h.engine.subscriberCount == 0 })
        }
    }

    /// Review round 2, N2: a full lane must not kill an honest client. The request that
    /// finds no room is answered with an error; the link stays, the read loop never waits,
    /// and later requests are served.
    @Test func aRequestThatFindsItsLaneFullIsRefusedAndTheLinkStays() async throws {
        try await withServers(limits: limits { $0.requestsPerLane = 2 }, manyProjects: true) { h in
            let client = try await connectControl(h)
            try await send(ClientMessage.ping(nonce: LinkAck.nonce(received: 0, sequence: 1)), on: client)
            for _ in 1...10 { try await send(ClientMessage.listProjects, on: client) }
            var refused = 0
            var served = 0
            while refused + served < 10 {
                switch try await readMessage(ServerMessage.self, from: client) {
                case .error(ControlServer.tooManyRequests)?: refused += 1
                case .projects?:
                    served += 1
                    // Acknowledge generously, as a client that reads: the window stays open.
                    try await send(ClientMessage.ping(nonce: LinkAck.nonce(received: 1 << 40, sequence: Int64(served + 1))), on: client)
                case nil: Issue.record("the connection ended")
                    refused = 10
                default: break
                }
            }
            // One running, two queued at most at a time; the rest were told so.
            #expect(served >= 3 && refused >= 1 && served + refused == 10, "\(served) served, \(refused) refused")
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
            _ = try await readUntil(client) { $0 == .error("unknown session") }
            #expect(await h.engine.subscriberCount == 1)
            await client.close()
        }
    }

    /// Audit finding 10: a laptop that slept without closing left its connection on the
    /// host for good. A laptop that pings and then goes silent is dropped.
    @Test func aLaptopThatPingsAndGoesSilentIsDropped() async throws {
        try await withServers(limits: limits { $0.silentClient = .milliseconds(200) }, relay: .thisProcess) { h in
            let client = try await connectLaptop(h)
            #expect(await eventually { await h.engine.remoteClientCount == 1 })
            try await send(ClientMessage.ping(nonce: 1), on: client)
            try await send(ClientMessage.ping(nonce: 2), on: client)
            _ = try await readUntil(client) { $0 == .pong(nonce: 2) }
            #expect(try await readMessage(ServerMessage.self, from: client) == nil)
            #expect(await eventually { await h.engine.remoteClientCount == 0 })
        }
    }

    /// The same laptop seen from the write side: it stops taking bytes without closing.
    /// A write that makes no progress for the limit ends the connection.
    @Test func aLaptopThatStopsReadingIsDropped() async throws {
        try await withServers(limits: limits { $0.stalledWrite = .milliseconds(200) }, relay: .thisProcess, manyProjects: true) { h in
            let client = try await connectLaptop(h)
            #expect(await eventually { await h.engine.remoteClientCount == 1 })
            for _ in 1...3 { try await send(ClientMessage.listProjects, on: client) }
            // Nothing is read: the reply fills the socket and the write stalls.
            #expect(await eventually { await h.engine.remoteClientCount == 0 })
            await client.close()
        }
    }

    /// The Studio's own window shares this Mac: its socket closes when it does, so neither
    /// limit applies to it, pings or not. Nor to a client that never pinged.
    @Test func aLocalClientIsNeverTimedOut() async throws {
        let short = limits {
            $0.silentClient = .milliseconds(50)
            $0.stalledWrite = .milliseconds(50)
        }
        try await withServers(limits: short, relay: .thisProcess) { h in
            let local = try await connectControl(h)
            try await send(ClientMessage.ping(nonce: 1), on: local)
            _ = try await readUntil(local) { $0 == .pong(nonce: 1) }
            let quietLaptop = try await connectLaptop(h)
            try await Task.sleep(for: .milliseconds(250))
            for client in [local, quietLaptop] {
                try await send(ClientMessage.interrupt(sessionId: "nope"), on: client)
                _ = try await readUntil(client) { $0 == .error("unknown session") }
                await client.close()
            }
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

    /// Review Focus #5 end to end: two clients decide at once; the agent gets one answer and
    /// both clients see the same single resolution.
    @Test func twoClientsDecideOneAnswer() async throws {
        try await withServers { h in
            let studio = try await connectControl(h)
            let laptop = try await connectControl(h)
            let (agent, record) = try await pendingRequest(h)
            _ = try await readUntil(studio) { $0.hostEvent?.createdDecision?.id == record.id }
            _ = try await readUntil(laptop) { $0.hostEvent?.createdDecision?.id == record.id }

            try await send(ClientMessage.decide(id: record.id, verdict: .allow, message: nil), on: studio)
            try await send(ClientMessage.decide(id: record.id, verdict: .deny, message: nil), on: laptop)

            let winner: DecisionStatus = await agent.value.verdict == .allow ? .allowed : .denied
            for client in [studio, laptop] {
                let resolved = try await readUntil(client) { $0.hostEvent?.resolvedDecision != nil }
                #expect(resolved.hostEvent?.resolvedDecision?.status == winner)
            }
            // The losing client also got the current record directly; never a second answer.
            #expect(try h.store.decision(id: record.id)?.status == winner)
            #expect(h.agents.agent(of: record.sessionId)?.calls.answers.count == 1)
            await studio.close()
            await laptop.close()
        }
    }

    /// What a client cannot show, it cannot approve: a request with notes (what changes how
    /// its command runs) is approved only by a client whose `hello` announced `notesCards`. The refusal names the decision, which comes back pending.
    @Test func aClientThatCannotShowNotesCannotApproveARequestWithNotes() async throws {
        try await withServers { h in
            let request = Asked.tool("Bash", ["command": "npm test unit", "run_in_background": true], id: "bg")
            let (agent, record) = try await pendingRequest(h, request: request)
            #expect(record.notes == ["in background"])
            let approve = ClientMessage.decide(id: record.id, verdict: .allow, message: nil)
            let refusal = ServerMessage.failure(HostError(
                .refused, message: HostEngine.notesNeedUpdate, subject: HostErrorSubject(request: "decide", itemId: record.id.uuidString)))
            // A client from before notes were drawn: whatever protocol it names, it does
            // not announce `notesCards`.
            for hello in [ClientMessage.hello(cursor: nil, protocolVersion: 2, features: nil),
                          .hello(cursor: nil, features: [ClientFeature.structuredErrors.rawValue])] {
                let old = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
                // Before its hello a connection has announced nothing at all. The refusal and
                // the decision, handed back still pending, travel in lanes of their own.
                try await send(approve, on: old)
                var early: [ServerMessage?] = []
                for _ in 0..<2 { early.append(try await readMessage(ServerMessage.self, from: old)) }
                #expect(early.contains(.error(HostEngine.notesNeedUpdate)))
                #expect(early.contains { $0?.hostEvent?.resolvedDecision == record })
                try await send(hello, on: old)
                _ = try await readUntil(old) { $0.hostEvent?.isSnapshot == true }
                try await send(approve, on: old)
                // Other pushes may come in between: read until both have arrived.
                var (refused, handedBack) = (false, false)
                _ = try await readUntil(old) { message in
                    refused = refused || message == refusal || message == .error(HostEngine.notesNeedUpdate)
                    handedBack = handedBack || message.hostEvent?.resolvedDecision == record
                    return refused && handedBack
                }
                await old.close()
            }
            #expect(try h.store.decision(id: record.id)?.status == .pending)
            #expect(h.agents.agent(of: record.sessionId)?.calls.answers.isEmpty == true)
            // It may still deny; a current client approves.
            let current = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            try await send(ClientMessage.hello(cursor: nil, features: ClientFeature.announced), on: current)
            try await send(approve, on: current)
            #expect(await agent.value.verdict == .allow)
            await current.close()
        }
    }

    /// What a card shows beyond its detail reaches the client: a record sent without its
    /// notes, question, plan, form or session scope would offer Approve for less than was asked.
    @Test func aDecisionTravelsWithEverythingItsCardShows() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let whole = DecisionRecord(
            id: UUID(), sessionId: "s", requestId: "r", toolName: "Bash", headline: "h", detail: "npm test", status: .pending,
            decidedBy: nil, reason: nil, createdAt: now, decidedAt: nil, ruleReason: "git push", question: Asked.colors,
            plan: "npm test", form: Asked.nameForm, offersSessionScope: true, notes: ["in background", "timeout 600 s"])
        for message in [ServerMessage.event(seq: 1, .decisionCreated(whole)), .event(seq: 2, .decisionResolved(whole)),
                        .event(seq: 3, .snapshot(sessions: [], pending: [whole], resolved: []))] {
            let line = try #require(ControlServer.encode(message))
            #expect(try LineCodec.decode(ServerMessage.self, from: line) == message)
        }
        // A detail the line had to shorten can no longer be approved, and its plan goes with it.
        let cut = whole.withDetail("npm")
        #expect(cut.detailTruncated && cut.plan == nil)
        #expect(cut.notes == whole.notes && cut.question == whole.question && cut.form == whole.form && cut.offersSessionScope)
        #expect(whole.withDetail(whole.detail) == whole)
    }

    /// A snapshot always encodes, whatever its decisions carry: the fullest snapshot of
    /// decisions with the largest forms, questions, plans and notes there can be is sent
    /// with its decisions bare, each marked truncated, and never fails to encode.
    @Test func aSnapshotOfTheLargestDecisionsStillEncodes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let wide = String(repeating: "\u{1F9EA}", count: FormSchema.maxLabel)
        let choices = (0..<FormSchema.maxChoices).map { _ in wide }
        let form = FormPrompt(
            message: String(repeating: "\u{1F9EA}", count: FormSchema.maxMessage),
            fields: (0..<FormSchema.maxFields).map { FormField(key: "k\($0)", label: wide, kind: .choice(choices), required: true) },
            url: "https://example.com/" + String(repeating: "u", count: FormSchema.maxURL - 20))
        let option = QuestionOption(
            label: String(repeating: "\u{1F9EA}", count: QuestionLimits.maxLabel),
            description: String(repeating: "\u{1F9EA}", count: QuestionLimits.maxDescription), recommended: false)
        let item = QuestionItem(
            question: String(repeating: "\u{1F9EA}", count: QuestionLimits.maxQuestion), header: "h",
            options: Array(repeating: option, count: QuestionLimits.maxOptions), multiSelect: true)
        let question = QuestionPrompt(items: Array(repeating: item, count: QuestionLimits.maxQuestions))
        let detail = String(repeating: "d", count: Headline.maxDetailBytes)
        func record(_ index: Int, _ status: DecisionStatus) -> DecisionRecord {
            DecisionRecord(
                id: UUID(), sessionId: "s", requestId: "r\(index)", toolName: "Bash",
                headline: String(repeating: "\u{1F9EA}", count: Headline.maxLength), detail: detail, status: status,
                decidedBy: nil, reason: nil, createdAt: now, decidedAt: nil, ruleReason: "git push", question: question,
                plan: detail, form: form, offersSessionScope: true, notes: Array(repeating: wide, count: 8))
        }
        let pending = (0..<HostEngine.maxSnapshotPending).map { record($0, .pending) }
        let resolved = (0..<HostEngine.maxSnapshotResolved).map { record($0, .denied).summarized() }
        let snapshot = ServerMessage.event(seq: 1, .snapshot(sessions: [], pending: pending, resolved: resolved))
        // Whole, and with the details shortened, it is over the line cap.
        #expect((try? LineCodec.encode(snapshot)) == nil)
        #expect((try? LineCodec.encode(snapshot.mappingDecisions { $0.withDetail("x") })) == nil)
        let line = try #require(ControlServer.encode(snapshot))
        #expect(line.count <= LineCodec.maxLineBytes)
        guard case .event(_, .snapshot(_, let sent, let decided, _)) = try LineCodec.decode(ServerMessage.self, from: line) else {
            Issue.record("not a snapshot")
            return
        }
        // Every decision still names itself, and none can be approved.
        #expect(sent.map(\.id) == pending.map(\.id) && decided.map(\.id) == resolved.map(\.id))
        for record in sent + decided {
            #expect(record.detailTruncated && record.detail == ControlServer.droppedDetail)
            #expect(record.form == nil && record.question == nil && record.plan == nil && record.notes.isEmpty)
            #expect(!record.offersSessionScope)
        }
        // A resolved record is listed without what only a pending card needs.
        let summary = record(0, .denied).summarized()
        #expect(summary.detail.isEmpty && summary.form == nil && summary.question == nil && summary.plan == nil)
        #expect(summary.notes.count == 8 && summary.detailTruncated)
        // One decision alone travels whole.
        let one = ServerMessage.event(seq: 2, .decisionCreated(record(0, .pending)))
        #expect(try LineCodec.decode(ServerMessage.self, from: try #require(ControlServer.encode(one))) == one)
    }

    /// A permission hook of what is left of the terminal engine gets no verdict, at once:
    /// approvals go only through the agents' protocols.
    @Test func aPermissionHookGetsNoVerdict() async throws {
        try await withServers { h in
            try h.addSession()
            let envelope = HookEnvelope(
                kind: .permissionRequest, sessionId: "s-1", requestId: UUID(),
                payload: ["hook_event_name": "PermissionRequest", "tool_name": "Read", "tool_input": ["file_path": "/usr/include/stdio.h"]])
            let hook = try await connectHook(h, envelope)
            let reply = try #require(try await readMessage(HookReply.self, from: hook))
            #expect(reply.verdict == nil && reply.message == nil && reply.updatedInput == nil)
            #expect(reply.requestId == envelope.requestId)
            #expect(try await readMessage(HookReply.self, from: hook) == nil)
            #expect(try h.store.pendingDecisions().isEmpty)
            #expect(try h.store.recentResolved(limit: 5).isEmpty)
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

    /// M3: a hook connection must send its envelope promptly or it is closed. "Promptly" is
    /// the intake's own first-line timeout, shown by order instead of by a stopwatch: a
    /// silent connection made earlier, to an intake that waits an hour, is still served
    /// after the one to the 200 ms intake was closed.
    @Test func aSilentHookConnectionIsClosed() async throws {
        try await withServers(firstLineTimeout: .milliseconds(200)) { h in
            try h.addSession()
            let patientPath = h.paths.hookSocket.deletingLastPathComponent().appendingPathComponent("patient.sock").path
            let patient = try HookIntake(engine: h.engine, path: patientPath, firstLineTimeout: .seconds(3_600))
            try patient.start()
            defer { patient.stop() }
            let waiting = try await UnixSocketClient.connect(path: patientPath)
            let silent = try await UnixSocketClient.connect(path: h.paths.hookSocket.path)
            // End of stream: the host closed it. (This side giving up would throw instead.)
            #expect(try await readMessage(HookReply.self, from: silent) == nil)
            // The patient intake's connection is older and just as silent, and still open.
            #expect(try h.session()?.status == .working)
            try await send(h.event(.stop), on: waiting)
            #expect(try await readMessage(HookReply.self, from: waiting) == nil)
            #expect(try h.session()?.status == .idle)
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
