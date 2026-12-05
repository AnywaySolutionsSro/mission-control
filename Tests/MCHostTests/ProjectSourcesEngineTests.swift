import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-ROOTS, P1 over the protocol: listing, browsing, previewing, adding and removing
/// sources and explicit projects; each change is saved into the config file, rescanned and
/// announced to every client, and from a laptop needs a presence proof.
@Suite(.timeLimit(.minutes(2))) struct ProjectSourcesEngineTests {
    /// A harness whose config file exists and whose `~` is a temporary folder.
    private func rig() async throws -> (EngineHarness, SourceTree) {
        let h = try EngineHarness()
        try h.config.save(to: h.paths.config)
        let tree = try SourceTree()
        await h.engine.useProjectHome(tree.path)
        return (h, tree)
    }

    private func stored(_ h: EngineHarness) throws -> [ProjectSource] {
        try HostConfig.load(from: h.paths.config).projectSources
    }

    /// The harness's own entries: its projects folder and `demo`, an explicit project.
    private func harnessStatuses(_ h: EngineHarness) -> [ProjectSourceStatus] {
        [ProjectSourceStatus(source: h.config.projectSources[0], projectCount: 0),
         ProjectSourceStatus(source: h.config.projectSources[1], projectCount: 1)]
    }

    @Test func addingAFolderSuggestsAndAddingASuggestionMakesItAProject() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("cad/followme")
        try tree.folder("cad/bracket", git: true)
        let recorder = await h.subscribe()
        let demo = ProjectInfo(name: "demo", path: h.projectPath)
        let bracket = ProjectInfo(name: "bracket", path: tree.path + "/cad/bracket")
        let followme = ProjectInfo(name: "followme", path: tree.path + "/cad/followme", hasGit: false)
        let replies = await h.engine.handle(.addProjectSource(path: "~/cad/", kind: .folder, depth: 1))
        let cad = ProjectSource(path: "~/cad")
        let suggesting = harnessStatuses(h) + [
            ProjectSourceStatus(source: cad, projectCount: 2, suggestions: [bracket, followme]),
        ]
        // A folder adds no project: it suggests its repository and its plain folder (PRJ1).
        #expect(replies == [.projectSources(suggesting), .projects([demo])])
        #expect(try stored(h).last == cad)
        #expect(await eventually { recorder.messages.contains(.projectSources(suggesting)) })
        // One click on the suggestion: it is a project now, and no longer suggested.
        let added = await h.engine.handle(.addProjectSource(path: bracket.path, kind: .project))
        let explicit = ProjectSource(path: "~/cad/bracket", kind: .project)
        let statuses = harnessStatuses(h) + [
            ProjectSourceStatus(source: cad, projectCount: 1, suggestions: [followme]),
            ProjectSourceStatus(source: explicit, projectCount: 1),
        ]
        #expect(added == [.projectSources(statuses), .projects([bracket, demo])])
        #expect(await h.engine.handle(.listProjects) == [.projects([bracket, demo])])
        #expect(await h.engine.knownProjects() == [bracket, demo])
        // Removing it by its path as listed: only the list changes, the folder stays.
        let removed = await h.engine.handle(.removeProjectSource(path: bracket.path))
        #expect(removed.last == .projects([demo]))
        #expect(FileManager.default.fileExists(atPath: bracket.path + "/.git"))
        #expect(try stored(h) == h.config.projectSources + [cad])
        #expect(await h.engine.handle(.removeProjectSource(path: "~/cad")).first == .projectSources(harnessStatuses(h)))
        #expect(await h.engine.handle(.removeProjectSource(path: "~/cad")) == [.error(HostEngine.notASource)])
        recorder.cancel()
    }

    @Test func aProjectOutsideTheSourcesOrAWorktreeIsRefused() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("loose", git: true)
        try tree.folder("code/app", git: true)
        try tree.worktree("code/app-wt", of: tree.path + "/code/app")
        #expect(await h.engine.handle(.addProjectSource(path: "~/loose", kind: .project))
            == [.error(ProjectSourceGuard.Refusal.outsideSources.message)])
        _ = await h.engine.handle(.addProjectSource(path: "~/code"))
        #expect(await h.engine.handle(.addProjectSource(path: "~/code/app-wt"))
            == [.error(ProjectSourceGuard.Refusal.worktree.message)])
        #expect(await h.engine.handle(.addProjectSource(path: "~/code/../loose"))
            == [.error(ProjectSourceGuard.Refusal.notPlain.message)])
        // Nothing reached through these is startable.
        for path in [tree.path + "/loose", tree.path + "/code/app", tree.path + "/code/app-wt"] {
            #expect(await h.engine.handle(.startSession(projectPath: path, prompt: nil)) == [.error("unknown project")])
        }
    }

    /// The supervisor (its project page and `list_projects`) sees only explicit projects.
    @Test func theSupervisorSeesOnlyExplicitProjects() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        let suggested = try h.makeFolder("projects/suggested", git: true)
        let engine = h.engine
        let supervisor = SupervisorService(
            store: h.store, keys: FakeKeys(nil), budget: SupervisorBudgetConfig(billingDay: 1),
            projects: { await engine.knownProjects() }, git: .fake)
        #expect(await supervisor.listedProjects() == [ProjectInfo(name: "demo", path: h.projectPath)])
        #expect(await supervisor.project(suggested) == nil)
        #expect(await supervisor.project(h.projectPath) != nil)
    }

    @Test func aFolderPreviewLeavesOutProjectsAlreadyAdded() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("outer/work/a", git: true)
        try tree.folder("outer/work/b", git: true)
        _ = await h.engine.handle(.addProjectSource(path: "~/outer/work", kind: .folder))
        _ = await h.engine.handle(.addProjectSource(path: "~/outer/work/a", kind: .project))
        #expect(await h.engine.handle(.previewProjectSource(path: "~/outer", kind: .folder, depth: 2))
            == [.projectSourcePreview(ProjectSourcePreview(path: "~/outer", kind: .folder, depth: 2, projectCount: 1, sampleNames: ["b"]))])
        #expect(HostEngine.previewed(ProjectScanner(sources: []).report(), kind: .folder) == (0, []))
    }

    /// PRJ1: a plain folder is suggested, but never one no project may be in (`~/Library`),
    /// nor a standard home folder itself (`~/Documents`, …): what is inside that may be, and
    /// it can still be added by path.
    @Test func aHomeSourceNeverSuggestsItsLibraryNorItsStandardFolders() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("Library/Caches")
        try tree.folder("Applications")
        for name in ProjectSourceGuard.standardHomeFolders {
            try tree.folder(name + "/inside")
        }
        try tree.folder("Music", git: true)
        try tree.folder("Documents/letters", git: true)
        try tree.folder("notes/2026")
        for depth in ProjectSourceLimits.depths {
            let replies = await h.engine.handle(.previewProjectSource(path: "~", kind: .folder, depth: depth))
            let names = depth == 1 ? ["notes"] : ["letters", "notes"]
            #expect(replies == [.projectSourcePreview(ProjectSourcePreview(
                path: "~", kind: .folder, depth: depth, projectCount: names.count, sampleNames: names,
                needsConfirmation: true))], "depth \(depth)")
        }
        _ = await h.engine.handle(.addProjectSource(path: "~", kind: .folder, depth: 1, confirmHome: true))
        let added = await h.engine.handle(.addProjectSource(path: "~/Documents", kind: .project))
        #expect(added.last == .projects([
            ProjectInfo(name: "Documents", path: tree.path + "/Documents", hasGit: false),
            ProjectInfo(name: "demo", path: h.projectPath),
        ]))
    }

    /// The entry gates read the explicit entries only: no folder is walked for them.
    @Test func theGatesWalkNoFolder() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        let locked = try tree.folder("locked/inner", git: true).deletingLastPathComponent()
        _ = await h.engine.handle(.addProjectSource(path: locked.path, kind: .folder))
        let entries = await h.engine.explicitEntries()
        #expect(entries.map(\.source.kind) == [.project] && entries.map(\.url.path) == [h.projectPath])
        // A folder source that can't be read changes nothing for them.
        #expect(chmod(locked.path, 0) == 0)
        defer { _ = chmod(locked.path, 0o755) }
        #expect(await h.engine.scanProjects().map(\.name) == ["demo"])
    }

    @Test func aFullSettingsFileSaysSo() {
        #expect(HostEngine.saveProblem(HostConfigError.tooLarge("/c")) == HostEngine.settingsFull)
        #expect(HostEngine.saveProblem(HostConfigError.writeFailed("/c")) == HostEngine.sourcesNotSaved)
    }

    @Test func previewAndBrowseChangeNothing() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        for index in 0..<10 {
            try tree.folder("code/p\(index)", git: true)
        }
        let preview = await h.engine.handle(.previewProjectSource(path: "~/code"))
        #expect(preview == [.projectSourcePreview(ProjectSourcePreview(
            path: "~/code", kind: .folder, depth: 1, projectCount: 10,
            sampleNames: (0..<ProjectSourceLimits.maxSampleNames).map { "p\($0)" }))])
        #expect(await h.engine.handle(.previewProjectSource(path: "/"))
            == [.projectSourcePreview(ProjectSourcePreview(path: "/", kind: nil, depth: 1, refusal: ProjectSourceGuard.Refusal.wholeDisk.message))])
        #expect(await h.engine.handle(.previewProjectSource(path: "/", depth: 2))
            == [.projectSourcePreview(ProjectSourcePreview(path: "/", kind: nil, depth: 2, refusal: ProjectSourceGuard.Refusal.wholeDisk.message))])
        _ = await h.engine.handle(.addProjectSource(path: "~/code"))
        #expect(await h.engine.handle(.previewProjectSource(path: "~/code/p1", kind: .project, depth: nil))
            == [.projectSourcePreview(ProjectSourcePreview(path: "~/code/p1", kind: .project, depth: 1, projectCount: 1, sampleNames: ["p1"]))])
        #expect(await h.engine.handle(.browseDirectory(path: "~")) == [.directoryListing(DirectoryListing(path: "~", names: ["code"]))])
        #expect(try stored(h).count == 3)
    }

    @Test func refusalsAreAnsweredAndNothingIsSaved() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("code")
        try tree.folder("code/inner")
        #expect(await h.engine.handle(.addProjectSource(path: "/etc")) == [.error(ProjectSourceGuard.Refusal.system.message)])
        // The home folder needs the user's confirmation.
        #expect(await h.engine.handle(.addProjectSource(path: "~"))
            == [.error(ProjectSourceGuard.Refusal.unconfirmedHome.message)])
        #expect(await h.engine.handle(.previewProjectSource(path: "~")).first.map { message in
            if case .projectSourcePreview(let preview) = message { return preview.needsConfirmation }
            return false
        } == true)
        #expect(try stored(h).count == 2)
        #expect(await h.engine.handle(.addProjectSource(path: "~", confirmHome: true)).count == 2)
        #expect(try stored(h).last == ProjectSource(path: "~"))
        // A config file that cannot be read is never overwritten from memory.
        try FileManager.default.removeItem(at: h.paths.config)
        #expect(await h.engine.handle(.addProjectSource(path: "~/code")) == [.error(HostEngine.sourcesNotSaved)])
        #expect(await h.engine.handleSources(.listProjects) == [.error("not a project source message")])
    }

    @Test func aLaptopNeedsAProofForEveryChange() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        // A repository inside: Detect takes `~/code` for a folder of projects.
        try tree.folder("code/inner", git: true)
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: laptop.raw))
        let add = ClientMessage.addProjectSource(path: "~/code", kind: nil, depth: 1)
        #expect(await h.engine.handle(add, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        let proof = try laptop.proof(.addSource(path: "~/code", kind: nil, depth: 1), at: h.clock.now)
        let signed = ClientMessage.addProjectSource(path: "~/code", kind: nil, depth: 1, proof: proof)
        #expect(await h.engine.handle(signed, client: client).count == 2)
        // Adding a suggestion is a change like any other.
        let project = ClientMessage.addProjectSource(path: "~/code/inner", kind: .project)
        #expect(await h.engine.handle(project, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        #expect(await h.engine.handle(.removeProjectSource(path: "~/code"), client: client)
            == [.error(PresenceGate.Refusal.missing.message)])
        let removal = try laptop.proof(.removeSource(path: "~/code"), at: h.clock.now)
        #expect(await h.engine.handle(.removeProjectSource(path: "~/code", proof: removal), client: client).count == 2)
        // Reading needs no proof.
        #expect(await h.engine.handle(.listProjectSources, client: client).count == 1)
    }

    @Test func reloadedSourcesAreAnnouncedOnlyWhenTheyChange() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        let recorder = await h.subscribe()
        await h.engine.reconfigure(h.config, notifier: nil)
        var edited = h.config
        edited.setProjectSources(h.config.projectSources + [ProjectSource(path: tree.path, depth: 2)])
        await h.engine.reconfigure(edited, notifier: nil)
        #expect(await eventually {
            recorder.messages.filter { if case .projectSources = $0 { return true } else { return false } }.count == 1
        })
        recorder.cancel()
    }

    @Test func aProjectWithoutGitHasNoWorktree() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        let plain = try tree.folder("cad/plain")
        _ = await h.engine.handle(.addProjectSource(path: tree.path + "/cad", kind: .folder))
        _ = await h.engine.handle(.addProjectSource(path: plain.path, kind: .project))
        let start = ClientMessage.startSession(projectPath: plain.path, prompt: nil, isolation: .worktree)
        #expect(await h.engine.handle(start) == [.error(HostEngine.worktreeNeedsGit)])
    }
}
