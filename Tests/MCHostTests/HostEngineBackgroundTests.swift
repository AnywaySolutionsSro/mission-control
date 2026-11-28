import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The engine with a background watch reading `dir`'s transcript for every session.
private struct BackgroundHarness {
    let h: EngineHarness
    let dir: TranscriptDir

    init(pushFinished: Bool = false) async throws {
        let dir = try TranscriptDir()
        let transcript = dir.transcript
        self.dir = dir
        h = try EngineHarness(background: BackgroundTaskWatch(root: dir.root, locate: { _ in transcript }))
        if pushFinished {
            var config = h.config
            config.ntfy = config.ntfy.with(pushKinds: [.finished])
            await h.engine.reconfigure(config, notifier: NtfyNotifier(config: config.ntfy, http: h.poster, log: { _ in }))
        }
    }

    func cleanup() {
        h.cleanup()
        dir.cleanup()
    }

    func append(_ lines: Substring...) throws {
        try dir.append(lines.map { String($0) + "\n" }.joined())
    }

    func startShell(_ toolUseId: String = "toolu_1", task: String = "b1", command: String = "gh run watch 46160570800") throws {
        try append(BackgroundLines.bash(toolUseId, command: command), BackgroundLines.shellStarted(toolUseId, task: task))
    }

    func tasks(_ id: String = "s-1") async -> [BackgroundTaskInfo]? {
        await h.engine.flaggedSession(id)?.backgroundTasks
    }
}

private func withBackground(pushFinished: Bool = false, _ body: (BackgroundHarness) async throws -> Void) async throws {
    let harness = try await BackgroundHarness(pushFinished: pushFinished)
    defer { harness.cleanup() }
    try await body(harness)
}

@Suite struct HostEngineBackgroundTests {
    @Test func aTurnThatEndsWithAShellRunningIsIdleWithBackgroundWork() async throws {
        try await withBackground(pushFinished: true) { b in
            try b.h.addSession(status: .working)
            let recorder = await b.h.subscribe()
            try b.startShell()
            _ = await b.h.engine.handleHook(b.h.event(.stop))
            #expect(try b.h.session()?.status == .idle)
            #expect(await b.tasks()?.map(\.summary) == ["gh run watch 46160570800"])
            #expect(await recorder.waitFor { events in
                events.contains { $0.updatedSession?.backgroundTasks?.first?.id == "b1" }
            })
            // Claude continues by itself: no "finished its turn" push.
            try await Task.sleep(for: .milliseconds(30))
            #expect(b.h.poster.posted.isEmpty)
        }
    }

    @Test func aTurnWithNothingInTheBackgroundStillPushesFinished() async throws {
        try await withBackground(pushFinished: true) { b in
            try b.h.addSession(status: .working)
            _ = await b.h.engine.handleHook(b.h.event(.stop))
            #expect(await eventually { b.h.poster.posted == ["demo finished its turn"] })
        }
    }

    @Test func theSnapshotCarriesBackgroundWork() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .idle)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            let recorder = await b.h.subscribe()
            #expect(await recorder.waitFor { events in
                events.contains { event in
                    guard case .snapshot(let sessions, _, _, _) = event else { return false }
                    return sessions.first?.backgroundTasks?.count == 1
                }
            })
        }
    }

    @Test func maintenanceNoticesTheShellEnding() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .idle)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks()?.count == 1)
            let recorder = await b.h.subscribe()
            try b.append(BackgroundLines.enqueued(task: "b1"))
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks() == nil)
            #expect(await recorder.waitFor { events in
                events.contains { $0.updatedSession?.id == "s-1" && $0.updatedSession?.backgroundTasks == nil }
            })
            // Nothing changed: nothing more is stored.
            let count = try storedEventCount(b.h.store)
            await b.h.engine.refreshBackgroundTasks()
            #expect(try storedEventCount(b.h.store) == count)
        }
    }

    @Test func toolResultsAreReadAsTheyArrive() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .working)
            try b.startShell()
            _ = await b.h.engine.handleHook(b.h.event(.postToolUse))
            #expect(await b.tasks()?.count == 1)
        }
    }

    @Test func aResumedSessionForgetsWhatRanBefore() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .idle)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks()?.count == 1)
            _ = await b.h.engine.handleHook(b.h.event(.sessionStart, payload: ["source": .string("resume")]))
            #expect(await b.tasks() == nil)
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks() == nil)
        }
    }

    @Test func aCompactionKeepsTheShells() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .working)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            _ = await b.h.engine.handleHook(b.h.event(.sessionStart, payload: ["source": .string("compact")]))
            #expect(await b.tasks()?.count == 1)
        }
    }

    @Test func anEndedSessionHasNoBackgroundWork() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .idle)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            _ = await b.h.engine.handleHook(b.h.event(.sessionEnd, payload: ["reason": .string("logout")]))
            #expect(try b.h.session()?.status == .done)
            #expect(await b.tasks() == nil)
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks() == nil)
        }
    }

    @Test func aSessionThatIsNotRunningIsNotRead() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .interrupted)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks() == nil)
        }
    }

    @Test func codexSessionsHaveNone() async throws {
        try await withBackground { b in
            try b.h.store.upsert(SessionInfo(
                id: "c-1", name: "demo-c1", projectPath: b.h.projectPath, status: .idle,
                lastActivity: b.h.clock.now, task: nil, agent: .codex))
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            #expect(await b.tasks("c-1") == nil)
        }
    }

    @Test func aRemovedSessionIsForgotten() async throws {
        try await withBackground { b in
            let session = try b.h.addSession(status: .idle)
            try b.startShell()
            await b.h.engine.refreshBackgroundTasks()
            try await b.h.engine.remove(session)
            #expect(await b.h.engine.backgroundTaskCount == 0)
        }
    }

    @Test func storeFailuresAreLoggedAndNothingIsShown() async throws {
        try await withBackground { b in
            try b.h.addSession(status: .idle)
            try b.startShell()
            try b.h.breakTable("events")
            await b.h.engine.refreshBackgroundTasks()
            try b.h.store.rawDatabase.execute("DROP TABLE sessions")
            await b.h.engine.refreshBackgroundTasks()
            await b.h.engine.setBackgroundTasks([BackgroundLines.task], of: "gone")
            #expect(await b.h.engine.flaggedSession("gone") == nil)
        }
    }

    @Test func aSessionThatWentHasNothingToShow() async throws {
        try await withBackground { b in
            await b.h.engine.setBackgroundTasks([BackgroundLines.task], of: "gone")
            #expect(await b.h.engine.backgroundTaskCount == 0)
        }
    }

    @Test func withoutAWatchNothingIsTracked() async throws {
        try await withHarness { h in
            try h.addSession(status: .working)
            _ = await h.engine.handleHook(h.event(.stop))
            await h.engine.refreshBackgroundTasks()
            #expect(await h.engine.flaggedSession("s-1")?.backgroundTasks == nil)
        }
    }
}
