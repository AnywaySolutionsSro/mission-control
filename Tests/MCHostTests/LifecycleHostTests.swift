import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

private func withLoggingHarness(_ body: (EngineHarness, Lines) async throws -> Void) async throws {
    let lines = Lines()
    let harness = try EngineHarness(log: { if !isFlowLog($0) { lines.append($0) } })
    defer { harness.cleanup() }
    try await body(harness, lines)
}

private let busyKinds: [HookKind] = [
    .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure, .preCompact,
]

private func pendingDecision(session: String = "s-1", at date: Date) -> DecisionRecord {
    DecisionRecord(
        id: UUID(), sessionId: session, requestId: UUID().uuidString, toolName: "Bash", headline: "h", detail: "d",
        status: .pending, decidedBy: nil, reason: nil, createdAt: date, decidedAt: nil)
}

/// Makes every read of the sessions fail (an unknown status cannot be parsed).
private func corruptSessions(_ h: EngineHarness) throws {
    try h.store.rawDatabase.execute("UPDATE sessions SET status = 'bogus'")
}

private func transcript(_ name: String = "0f8e2c1a.jsonl") -> String {
    NSHomeDirectory() + "/.claude/projects/-private-tmp-demo/" + name
}

// MARK: - Busy hooks

@Suite struct LifecycleWorkingTests {
    @Test(arguments: busyKinds)
    func busyHooksMarkTheSessionWorking(_ kind: HookKind) async throws {
        try await withHarness { h in
            // A tool result never wakes an idle session (a background call can end after Stop).
            let ending: Set<HookKind> = [.postToolUse, .postToolUseFailure]
            try h.addSession(status: ending.contains(kind) ? .errored : .idle)
            let recorder = await h.subscribe()
            let reply = await h.engine.handleHook(h.event(kind, payload: ["tool_name": .string("Bash")]))
            #expect(reply.verdict == nil)
            #expect(try h.session()?.status == .working)
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.status == .working } })
        }
    }

    @Test(arguments: [SessionStatus.errored, .waitingOnMe, .done])
    func aNewTurnLeavesEveryOtherStatus(_ status: SessionStatus) async throws {
        try await withHarness { h in
            try h.addSession(status: status)
            _ = await h.engine.handleHook(h.event(.userPromptSubmit))
            #expect(try h.session()?.status == .working)
        }
    }

    @Test func aPendingDecisionKeepsTheSessionWaiting() async throws {
        try await withHarness { h in
            try h.addSession(status: .waitingOnMe)
            try h.store.insert(pendingDecision(at: h.clock.now))
            _ = await h.engine.handleHook(h.event(.preToolUse))
            #expect(try h.session()?.status == .waitingOnMe)
        }
    }

    @Test func anotherSessionsDecisionDoesNotKeepThisOneWaiting() async throws {
        try await withHarness { h in
            try h.addSession(status: .waitingOnMe)
            try h.store.insert(pendingDecision(session: "s-2", at: h.clock.now))
            _ = await h.engine.handleHook(h.event(.postToolUse))
            #expect(try h.session()?.status == .working)
        }
    }

    @Test func aWorkingSessionIsNotRewritten() async throws {
        try await withHarness { h in
            try h.addSession(status: .working)
            let before = try storedEventCount(h.store)
            _ = await h.engine.handleHook(h.event(.preToolUse))
            #expect(try storedEventCount(h.store) == before)
        }
    }

    @Test func postCompactChangesNothing() async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            _ = await h.engine.handleHook(h.event(.postCompact))
            #expect(try h.session()?.status == .idle)
        }
    }

    @Test func unknownSessionsAreIgnored() async throws {
        let kinds: [HookKind] = busyKinds + [.sessionStart, .sessionEnd, .statusLine]
        try await withHarness { (h: EngineHarness) async throws in
            for kind in kinds {
                _ = await h.engine.handleHook(h.event(kind, session: "ghost", payload: ["source": .string("startup")]))
            }
            #expect(try h.store.sessions().isEmpty)
            #expect(try storedEventCount(h.store) == 0)
        }
    }

    @Test func storeFailuresAreLogged() async throws {
        try await withLoggingHarness { h, lines in
            try h.addSession(status: .idle)
            try corruptSessions(h)
            _ = await h.engine.handleHook(h.event(.preToolUse))
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("startup")]))
            _ = await h.engine.handleHook(h.event(.statusLine, payload: ["model": .string("Opus")]))
            #expect(lines.all.filter { $0.hasPrefix("host: updating a session failed") }.count == 2)
            #expect(lines.all.contains { $0.hasPrefix("host: storing a session's status line failed") })
        }
    }
}

// MARK: - Session start and end

@Suite struct LifecycleStartEndTests {
    @Test(arguments: ["startup", "clear", "resume", "fork"])
    func aStartWaitsForAPrompt(_ source: String) async throws {
        try await withHarness { h in
            try h.addSession(status: .working)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string(source)]))
            #expect(try h.session()?.status == .idle)
        }
    }

    @Test func aCompactionStartKeepsWorking() async throws {
        try await withHarness { h in
            try h.addSession(status: .working)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("compact")]))
            _ = await h.engine.handleHook(h.event(.sessionStart))
            #expect(try h.session()?.status == .working)
        }
    }

    @Test func aStartLeavesASessionThatWaitsOnTheUser() async throws {
        try await withHarness { h in
            try h.addSession(status: .waitingOnMe)
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("startup")]))
            #expect(try h.session()?.status == .waitingOnMe)
        }
    }

    @Test func aValidTranscriptPathIsFollowed() async throws {
        let lines = Lines()
        let service = TimelineService.agents(home: NSHomeDirectory(), makeParser: { _ in FakeParser() }, log: { _ in })
        let h = try EngineHarness(log: { if !isFlowLog($0) { lines.append($0) } }, timeline: service)
        defer { h.cleanup() }
        try h.addSession()
        let name = UUID().uuidString.lowercased() + ".jsonl"
        _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["transcript_path": .string(transcript(name))]))
        // Followed: the session now has a timeline, and nothing was refused.
        #expect(await service.itemCount("s-1") == 0)
        #expect(lines.all.isEmpty)
        await service.remove(sessionId: "s-1")
    }

    @Test func aValidPathWithoutATimelineIsOnlyLogged() async throws {
        try await withLoggingHarness { h, lines in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["transcript_path": .string(transcript())]))
            #expect(lines.all == ["host: ignored a transcript path for session s-1"])
        }
    }

    @Test(arguments: [
        "/etc/passwd", "~/.claude/projects/-p/../../.ssh/id_ed25519.jsonl", "/tmp/x.jsonl",
        NSHomeDirectory() + "/.claude/projects/-p/notes.txt",
    ])
    func otherPathsAreIgnoredAndNeverLogged(_ path: String) async throws {
        try await withLoggingHarness { h, lines in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["transcript_path": .string(path)]))
            #expect(lines.all == ["host: session s-1 reported a transcript outside ~/.claude/projects; ignored"])
        }
    }

    @Test(arguments: ["logout", "prompt_input_exit", "other", "bypass_permissions_disabled"])
    func anEndIsDoneAndCleanedUpWithoutTheStartGrace(_ reason: String) async throws {
        try await withHarness { h in
            try h.addSession()
            let recorder = await h.subscribe()
            _ = await h.engine.handleHook(h.event(.sessionEnd, payload: ["reason": .string(reason)]))
            #expect(try h.session()?.status == .done)
            #expect(await h.engine.endedSessions == ["s-1"])
            // tmux has no session for it; the start grace has not passed, the end skips it.
            #expect(try await h.engine.reconcileSessions() == ["s-1"])
            #expect(await h.engine.endedSessions.isEmpty)
            #expect(await recorder.waitFor { $0.contains { if case .sessionRemoved(id: "s-1") = $0 { true } else { false } } })
        }
    }

    @Test func anEndWithoutAReasonIsDone() async throws {
        try await withHarness { h in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.sessionEnd))
            #expect(try h.session()?.status == .done)
        }
    }

    @Test(arguments: ["clear", "resume"])
    func anEndThatContinuesInTheSameProcessChangesNothing(_ reason: String) async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            _ = await h.engine.handleHook(h.event(.sessionEnd, payload: ["reason": .string(reason)]))
            #expect(try h.session()?.status == .idle)
            #expect(await h.engine.endedSessions.isEmpty)
        }
    }

    @Test func aStartAfterAnEndUnmarksTheSession() async throws {
        try await withHarness { h in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.sessionEnd, payload: ["reason": .string("other")]))
            _ = await h.engine.handleHook(h.event(.sessionStart, payload: ["source": .string("resume")]))
            #expect(await h.engine.endedSessions.isEmpty)
            #expect(try await h.engine.reconcileSessions().isEmpty)
        }
    }

    @Test func aFreshSessionWithoutAnEndKeepsItsGrace() async throws {
        try await withHarness { h in
            try h.addSession()
            #expect(try await h.engine.reconcileSessions().isEmpty)
        }
    }

    @Test func retiringAnEndedSessionUnmarksIt() async throws {
        try await withHarness { h in
            try h.addSession()
            _ = await h.engine.handleHook(h.event(.sessionEnd))
            #expect(await h.engine.handle(.retire(sessionId: "s-1")).isEmpty)
            #expect(await h.engine.endedSessions.isEmpty)
        }
    }
}


/// Live test B1/M1: Claude's prompt-suggestion subagent fires SubagentStop after every Stop.
@Suite struct SubagentHookTests {
    @Test(arguments: [HookKind.subagentStart, .subagentStop])
    func subagentHooksNeverMakeAnIdleSessionWorking(_ kind: HookKind) async throws {
        try await withHarness { h in
            try h.addSession(status: .idle)
            _ = await h.engine.handleHook(h.event(kind))
            #expect(try h.session()?.status == .idle)
        }
    }
}
