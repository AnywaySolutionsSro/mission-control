import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// P1: the one-time move to explicit projects. What the user worked in becomes a project;
/// the rest is suggested; worktrees never become projects; it runs once.
@Suite(.timeLimit(.minutes(2))) struct ProjectMigrationTests {
    private func insertActivity(_ h: EngineHarness, idea: String, message: String) throws {
        try h.store.withDatabase { db in
            try db.execute(
                """
                INSERT INTO supervisor_ideas (id, project_path, kind, title, dedupe_key, rationale, business_logic,
                    status, created_at, updated_at, run_id) VALUES (?, ?, 'feature', 't', 'k', 'r', 0, 'open', 0, 0, 'run')
                """, [.text(UUID().uuidString), .text(idea)])
            try db.execute(
                "INSERT INTO supervisor_messages (id, project_path, role, body, at) VALUES (?, ?, 'user', 'hi', 0)",
                [.text(UUID().uuidString), .text(message)])
        }
    }

    @Test func projectsInUseBecomeExplicitAndTheRestIsSuggested() async throws {
        let h = try EngineHarness(legacyProjects: ["elsewhere", "projects/wt"])
        defer { h.cleanup() }
        let idea = try h.makeFolder("projects/idea", git: true)
        let thread = try h.makeFolder("projects/thread", git: true)
        let idle = try h.makeFolder("projects/idle", git: true)
        let worktree = try h.makeFolder("projects/wt")
        try Data("gitdir: \(h.projectPath)/.git/worktrees/wt".utf8).write(to: URL(fileURLWithPath: worktree + "/.git"))
        let outside = try h.makeFolder("elsewhere", git: true)
        try h.addSession(id: "s-1")
        try insertActivity(h, idea: idea, message: thread)
        try insertActivity(h, idea: worktree, message: outside)
        try h.config.save(to: h.paths.config)

        let listed = await h.engine.handle(.listProjects)
        #expect(listed == [.projects([
            ProjectInfo(name: "demo", path: h.projectPath), ProjectInfo(name: "elsewhere", path: outside),
            ProjectInfo(name: "idea", path: idea), ProjectInfo(name: "thread", path: thread),
        ])])
        let saved = try HostConfig.load(from: h.paths.config)
        #expect(saved.explicitProjects == true)
        #expect(saved.projectSources == [
            ProjectSource(path: h.config.projectRoots[0]), ProjectSource(path: outside, kind: .project),
            ProjectSource(path: h.projectPath, kind: .project), ProjectSource(path: idea, kind: .project),
            ProjectSource(path: thread, kind: .project),
        ])
        guard case .projectSources(let statuses)? = await h.engine.handle(.listProjectSources).first else {
            Issue.record("no sources"); return
        }
        #expect(statuses.first?.suggestions.map(\.path) == [idle])
        // It ran once: a project removed now stays removed.
        _ = await h.engine.handle(.removeProjectSource(path: idea))
        #expect(await h.engine.knownProjects()?.contains { $0.path == idea } == false)
    }

    @Test func aMigrationThatCannotBeSavedStillAppliesForThisRun() async throws {
        let logs = LogRecorder()
        let h = try EngineHarness(log: logs.record, legacyProjects: [])
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        // No config file at all: the write fails, and the store's supervisor tables are gone.
        try h.store.withDatabase { db in try db.execute("DROP TABLE supervisor_messages") }
        // The sessions were read before the failure: their project still becomes one.
        #expect(await h.engine.knownProjects() == [ProjectInfo(name: "demo", path: h.projectPath)])
        #expect(logs.all.contains { $0.hasPrefix("host: reading the projects in use failed") })
        #expect(logs.all.contains { $0.hasPrefix("host: saving the project sources failed") })
        #expect(await h.engine.handle(.listProjects) == [.projects([ProjectInfo(name: "demo", path: h.projectPath)])])
    }

    /// A reload of a file the migration could not write migrates again, never drops it.
    @Test func aReloadOfTheUnwrittenFileMigratesAgain() async throws {
        let h = try EngineHarness(legacyProjects: [])
        defer { h.cleanup() }
        try h.addSession(id: "s-1")
        let demo = [ProjectInfo(name: "demo", path: h.projectPath)]
        #expect(await h.engine.knownProjects() == demo) // migrated; no file to write
        await h.engine.reconfigure(h.config, notifier: nil) // the legacy file, reloaded
        #expect(await h.engine.knownProjects() == demo)
    }

    /// A change is applied to the migrated list: removing a migrated project works at once.
    @Test func aChangeFirstMigrates() async throws {
        let h = try EngineHarness(legacyProjects: [])
        defer { h.cleanup() }
        try h.config.save(to: h.paths.config)
        try h.addSession(id: "s-1")
        let replies = await h.engine.handle(.removeProjectSource(path: h.projectPath))
        #expect(replies.last == .projects([]))
        let saved = try HostConfig.load(from: h.paths.config)
        #expect(saved.explicitProjects == true && saved.projectSources == h.config.projectSources)
    }
}
