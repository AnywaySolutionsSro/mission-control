import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Housekeeping in the engine: scans on demand and once a day, cleans only on a client's
/// request or (switched on) the safest class, and always by the scanner's rules.
@Suite struct HostEngineHousekeepingTests {
    /// The harness's project as a real repository that ignores `.build`, with one in it, and
    /// an old scratchpad; housekeeping pointed at the harness's folders, the Trash a folder.
    struct Setup {
        let h: EngineHarness
        let trashed: URL
        let build: String
        let scratchpad: String

        init(configured: Bool = true) async throws {
            h = try EngineHarness()
            trashed = h.base.appendingPathComponent("trashed")
            build = h.projectPath + "/.build"
            let scratch = h.base.appendingPathComponent("scratch").path
            scratchpad = scratch + "/-somewhere-else/s-9"
            let git = try GitFixture(withGh: false)
            defer { git.cleanup() }
            try git.run(["init", "-q", "-b", "main", h.projectPath])
            try Data(".build\n".utf8).write(to: URL(fileURLWithPath: h.projectPath + "/.gitignore"))
            for folder in [build, scratchpad, trashed.path] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            try Data(count: 50_000).write(to: URL(fileURLWithPath: build + "/blob"))
            if configured {
                let trashed = trashed
                await h.engine.useHousekeeping(home: h.base.path, scratchRoot: scratch) { url in
                    (try? FileManager.default.moveItem(at: url, to: trashed.appendingPathComponent(UUID().uuidString))) != nil
                }
            }
        }

        func report(_ replies: [ServerMessage]) -> HousekeepingReport? {
            for case .housekeeping(let report) in replies { return report }
            return nil
        }
    }

    @Test func aScanListsLeftoversAndACleanUpRemovesOnlyWhatIsNamedAndSafe() async throws {
        let s = try await Setup()
        defer { s.h.cleanup() }
        let stream = await s.h.subscribe()
        defer { stream.cancel() }
        let report = try #require(s.report(await s.h.engine.handle(.scanLeftovers)))
        #expect(report.items.map(\.path) == [s.build, s.scratchpad])
        #expect(report.items.allSatisfy(\.isSafe) && report.isComplete && report.lastCleanup == nil)
        #expect(report.reclaimableBytes >= 50_000 && report.volumeTotalBytes != nil)
        #expect(report.totals.map(\.label) == ["Claude transcripts", "Codex sessions", "Octopod’s own data"])
        #expect(await eventually { stream.messages.contains(.housekeeping(report)) })

        // Ids are looked up in a fresh scan: a path a client makes up names nothing.
        let forged = await s.h.engine.handle(.cleanUpLeftovers(ids: ["buildFolder:/etc", "worktree:" + s.h.projectPath]))
        guard case .housekeepingResult(let nothing)? = forged.first else {
            Issue.record("no result")
            return
        }
        #expect(nothing.cleaned.isEmpty && nothing.failed.isEmpty && nothing.freedBytes == 0)
        #expect(FileManager.default.fileExists(atPath: s.build))

        let replies = await s.h.engine.handle(.cleanUpLeftovers(ids: [report.items[0].id]))
        guard case .housekeepingResult(let result)? = replies.first else {
            Issue.record("no result")
            return
        }
        #expect(result.cleaned == [s.build] && result.failed.isEmpty && !result.automatic && result.freedBytes >= 50_000)
        #expect(!FileManager.default.fileExists(atPath: s.build))
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.trashed.path).count == 1)
        let after = try #require(s.report(replies))
        #expect(after.items.map(\.path) == [s.scratchpad] && after.lastCleanup == result)
    }

    @Test func whatCannotBeRemovedIsReported() async throws {
        let s = try await Setup()
        defer { s.h.cleanup() }
        let scratch = s.h.base.appendingPathComponent("scratch").path
        await s.h.engine.useHousekeeping(home: s.h.base.path, scratchRoot: scratch) { _ in false }
        // A session starts in the project between the scan the user saw and the click.
        let id = "buildFolder:" + s.build
        try s.h.addSession()
        guard case .housekeepingResult(let busy)? = await s.h.engine.handle(.cleanUpLeftovers(ids: [id, "scratchpad:" + s.scratchpad])).first
        else {
            Issue.record("no result")
            return
        }
        #expect(busy.cleaned.isEmpty)
        #expect(busy.failed == [s.scratchpad + ": could not be moved to the Trash"])
        #expect(FileManager.default.fileExists(atPath: s.build + "/blob"))
    }

    @Test func withoutAHomeFolderNothingIsScanned() async throws {
        let s = try await Setup(configured: false)
        defer { s.h.cleanup() }
        #expect(await s.h.engine.handle(.scanLeftovers) == [.error("housekeeping is not available")])
        #expect(await s.h.engine.handle(.cleanUpLeftovers(ids: ["buildFolder:" + s.build])) == [.error("housekeeping is not available")])
        #expect(await s.h.engine.supervisorLeftovers() == nil)
        #expect(await s.h.engine.supervisorDiskUsage(path: s.h.projectPath, depth: 1) == nil)
        await s.h.engine.housekeepIfDue()
        #expect(FileManager.default.fileExists(atPath: s.build))
    }

    @Test func theDailyScanOnlyCleansWhenTheUserTurnedThatOn() async throws {
        let s = try await Setup()
        defer { s.h.cleanup() }
        let stream = await s.h.subscribe()
        defer { stream.cancel() }
        @Sendable func reports() -> Int {
            stream.messages.filter { if case .housekeeping = $0 { true } else { false } }.count
        }
        // Not due yet: the first scan waits ten minutes after the start.
        await s.h.engine.housekeepIfDue()
        #expect(reports() == 0)
        s.h.clock.advance(by: HostEngine.housekeepingStartDelay + 1)
        await s.h.engine.housekeepIfDue()
        #expect(await eventually { reports() == 1 })
        #expect(FileManager.default.fileExists(atPath: s.build))
        await s.h.engine.housekeepIfDue()
        #expect(reports() == 1)

        // Switched on: the next day's scan removes the automatic classes (the build folder of
        // an idle project and the week-old scratchpad), and says so.
        var config = s.h.config
        config.housekeeping = HousekeepingConfig(cleansAutomatically: true)
        await s.h.engine.reconfigure(config, notifier: nil)
        s.h.clock.advance(by: HostEngine.housekeepingInterval)
        await s.h.engine.housekeepIfDue()
        #expect(!FileManager.default.fileExists(atPath: s.build))
        #expect(!FileManager.default.fileExists(atPath: s.scratchpad))
        @Sendable func results() -> [HousekeepingResult] {
            stream.messages.compactMap { message -> HousekeepingResult? in
                if case .housekeepingResult(let result) = message { return result }
                return nil
            }
        }
        #expect(await eventually { results().count == 1 })
        #expect(results().first?.automatic == true && results().first?.cleaned == [s.build, s.scratchpad])
        // Nothing left in that class the day after: a scan, and no result is announced.
        let before = reports()
        s.h.clock.advance(by: HostEngine.housekeepingInterval)
        await s.h.engine.housekeepIfDue()
        #expect(await eventually { reports() > before })
        #expect(results().count == 1)
    }

    @Test func theSupervisorReadsTheDiskThroughTheEngine() async throws {
        let s = try await Setup()
        defer { s.h.cleanup() }
        let engine = s.h.engine
        let access = SupervisorAppAccess.reading { engine }
        #expect(await access.leftovers()?.items.count == 2)
        let listing = try #require(await access.diskUsage(s.h.projectPath, 2))
        #expect(listing.contains(".build/") && listing.contains("    ") && listing.contains("blob"))
        #expect(await access.diskUsage("/etc", 1) == nil)
        try FileManager.default.createDirectory(atPath: s.h.base.path + "/empty", withIntermediateDirectories: true)
        #expect(await access.diskUsage(s.h.base.path + "/empty", 1) == "(empty)")
        let gone = SupervisorAppAccess.reading { nil }
        #expect(await gone.leftovers() == nil)
        #expect(await gone.diskUsage(s.h.projectPath, 1) == nil)
        let none = SupervisorAppAccess()
        #expect(await none.leftovers() == nil)
        #expect(await none.diskUsage("~", 1) == nil)
    }

    @Test func theSwitchIsOffUntilSetAndSurvivesTheConfigFile() throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        #expect(h.config.housekeeping == nil)
        #expect(HousekeepingConfig().cleansAutomatically == false)
        var config = h.config
        let old = try JSONDecoder().decode(HostConfig.self, from: try JSONEncoder().encode(config))
        #expect(old.housekeeping == nil)
        config.housekeeping = HousekeepingConfig(cleansAutomatically: true)
        let read = try JSONDecoder().decode(HostConfig.self, from: try JSONEncoder().encode(config))
        #expect(read.housekeeping?.cleansAutomatically == true)
    }
}

/// The supervisor's housekeeping tools.
@Suite struct HousekeepingToolsTests {
    static let safe = HousekeepingItem(
        kind: .worktree, path: "/Users/me/code/app/.claude/worktrees/agent-1", bytes: 4_600_000_000, isSafe: true, isAutomatic: true,
        note: "clean, merged into main, no session uses it")
    static let unsafe = HousekeepingItem(
        kind: .buildFolder, path: "/Users/me/code/app/dist", bytes: 12_000_000, isSafe: false, isAutomatic: false,
        note: "git does not ignore it: it may hold source")

    static func report(complete: Bool = true, volume: Bool = true, items: [HousekeepingItem] = [safe, unsafe]) -> HousekeepingReport {
        HousekeepingReport(
            scannedAt: Date(timeIntervalSince1970: 0), volumeTotalBytes: volume ? 2_000_000_000_000 : nil,
            volumeFreeBytes: volume ? 150_000_000_000 : nil, items: items,
            totals: [HousekeepingTotal(label: "Claude transcripts", path: "/Users/me/.claude/projects", bytes: 900_000)],
            isComplete: complete, lastCleanup: nil)
    }

    func call(_ name: String, _ input: JSONValue, _ context: ToolContext) async -> ToolOutcome {
        var remaining = SupervisorTools.maxRunBytes
        return await SupervisorTools.registry.call(name, input: input, context: context, remaining: &remaining)
    }

    @Test func theDiskAndTheLeftoversAreReadForTheModel() async {
        var context = ToolContext(kind: .chat, allowsPanelProposals: true)
        let unavailable = ToolOutcome.refused("housekeeping is not available on this host")
        #expect(await call("disk_overview", .null, context) == unavailable)
        #expect(await call("ai_leftovers", .null, context) == unavailable)
        #expect(await call("disk_usage", .object(["path": .string("~")]), context) == .refused("refused: not a folder housekeeping may look at"))
        #expect(await call("propose_cleanup", .object(["ids": .array([.string(Self.safe.id)])]), context)
            == .refused("refused: give the ids of the leftovers to remove"))

        context.app = SupervisorAppAccess(
            leftovers: { Self.report() },
            diskUsage: { path, depth in path == "~/code" ? "depth \(depth)" : nil })
        #expect(await call("disk_overview", .null, context) == .text("""
            disk: 150.0 GB free of 2000.0 GB
            AI leftovers found: 4.6 GB in 2 items
            safe to remove now: 4.6 GB
            Claude transcripts: 900 KB (reported only)
            """))
        guard case .text(let listed) = await call("ai_leftovers", .null, context) else {
            Issue.record("no listing")
            return
        }
        #expect(listed.contains("worktree:/Users/me/code/app/.claude/worktrees/agent-1 · 4.6 GB · safe · clean, merged into main"))
        #expect(listed.contains("buildFolder:/Users/me/code/app/dist · 12 MB · not safe · git does not ignore it"))
        #expect(await call("disk_usage", .object(["path": .string("~/code")]), context) == .text("depth 1"))
        #expect(await call("disk_usage", .object(["path": .string("~/code"), "depth": .number(9)]), context) == .text("depth 2"))
        #expect(await call("disk_usage", .object(["path": .string("/etc")]), context) == .refused("refused: not a folder housekeeping may look at"))
        #expect(await call("disk_usage", .null, context) == .refused("refused: not a folder housekeeping may look at"))
        let partial = HousekeepingTools.describe(Self.report(complete: false, volume: false, items: []))
        #expect(partial.hasPrefix("AI leftovers found: 0 KB in 0 items") && partial.contains("lower bounds") && partial.hasSuffix("(none)"))
    }

    @Test func aCleanUpProposalCarriesOnlyWhatTheHostCallsSafe() async {
        let context = ToolContext(kind: .chat, allowsPanelProposals: true, app: SupervisorAppAccess(leftovers: { Self.report() }))
        func ids(_ values: [String]) -> JSONValue { .object(["ids": .array(values.map(JSONValue.string))]) }
        #expect(await call("propose_cleanup", ids([Self.safe.id, Self.unsafe.id, "worktree:/etc"]), context)
            == .proposal(.cleanUp(items: [Self.safe])))
        #expect(await call("propose_cleanup", ids([Self.unsafe.id, "buildFolder:/"]), context)
            == .refused("refused: none of those is a leftover the host's rules allow removing"))
        #expect(await call("propose_cleanup", .object([:]), context) == .refused("refused: give the ids of the leftovers to remove"))
        // Not offered where no card would show it.
        #expect(await call("propose_cleanup", ids([Self.safe.id]), ToolContext(kind: .chat, app: context.app))
            == .refused("unknown tool or missing arguments"))
        #expect(SupervisorAgent.defaultText(for: .cleanUp(items: [Self.safe])) == SupervisorAgent.cleanupProposalText)
        #expect(SupervisorAnswer.ideas(.null).action == nil)
        #expect(SupervisorService.actionBytes(.cleanUp(items: [Self.safe])) > Self.safe.path.utf8.count)
    }

    @Test func thePanelStoresACleanUpProposalWithItsReply() async throws {
        let h = try ServiceHarness()
        defer { h.cleanup() }
        let clock = h.clock
        let service = SupervisorService(
            store: h.store, keys: h.keys, budget: SupervisorBudgetConfig(billingDay: 1), projects: { [] }, timeline: { _ in [] },
            app: SupervisorAppAccess(leftovers: { Self.report() }), runner: h.git, http: h.http, clock: { clock.now },
            calendar: TestCalendar.utc, log: { _ in })
        let use: JSONValue = .object([
            "type": .string("tool_use"), "id": .string("toolu_1"), "name": .string("propose_cleanup"),
            "input": .object(["ids": .array([.string(Self.safe.id)])]),
        ])
        h.http.enqueue(.reply(Responses.message([use], stop: "tool_use")))
        #expect(await service.handle(.sendSupervisorMessage(text: "What takes so much space? Clean it up.", context: nil), client: nil) == [])
        await service.waitForRuns()
        let thread = try await service.globalState()
        #expect(thread.last?.action == .cleanUp(items: [Self.safe]))
        #expect(thread.last?.body == SupervisorAgent.cleanupProposalText)
        let system = try #require(h.http.requests.first?.json["system"]?.stringValue)
        #expect(system.contains("Mac Studio") && system.contains("ai_leftovers") && system.contains("general advice"))
    }
}
