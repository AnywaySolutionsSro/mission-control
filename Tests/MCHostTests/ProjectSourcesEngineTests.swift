import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-ROOTS over the protocol: listing, browsing, previewing, adding and removing sources;
/// each change is saved into the config file, rescanned and announced to every client, and
/// from a laptop needs a presence proof.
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

    @Test func addingAFolderSavesRescansAndTellsEveryClient() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("cad/followme")
        try tree.folder("cad/bracket", git: true)
        let recorder = await h.subscribe()
        let replies = await h.engine.handle(.addProjectSource(path: "~/cad/", kind: .folder, depth: 1))
        let cad = ProjectSource(path: "~/cad")
        let projects = [
            ProjectInfo(name: "bracket", path: tree.path + "/cad/bracket"),
            ProjectInfo(name: "demo", path: h.projectPath),
            ProjectInfo(name: "followme", path: tree.path + "/cad/followme", hasGit: false),
        ]
        let statuses = [
            ProjectSourceStatus(source: ProjectSource(path: h.config.projectRoots[0]), projectCount: 1),
            ProjectSourceStatus(source: cad, projectCount: 2),
        ]
        #expect(replies == [.projectSources(statuses), .projects(projects)])
        #expect(try stored(h).last == cad)
        #expect(await eventually { recorder.messages.contains(.projects(projects)) })
        // New Session asks again and gets both sources' projects.
        #expect(await h.engine.handle(.listProjects) == [.projects(projects)])
        #expect(await h.engine.handle(.listProjectSources) == [.projectSources(statuses)])
        // Removing it saves and announces too.
        #expect(await h.engine.handle(.removeProjectSource(path: "~/cad")).first == .projectSources([statuses[0]]))
        #expect(try stored(h) == [statuses[0].source])
        #expect(await h.engine.handle(.removeProjectSource(path: "~/cad")) == [.error(HostEngine.notASource)])
        recorder.cancel()
    }

    @Test func previewAndBrowseChangeNothing() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        for index in 0..<10 {
            try tree.folder("code/p\(index)")
        }
        let preview = await h.engine.handle(.previewProjectSource(path: "~/code"))
        #expect(preview == [.projectSourcePreview(ProjectSourcePreview(
            path: "~/code", kind: .folder, depth: 1, projectCount: 10,
            sampleNames: (0..<ProjectSourceLimits.maxSampleNames).map { "p\($0)" }))])
        #expect(await h.engine.handle(.previewProjectSource(path: "/"))
            == [.projectSourcePreview(ProjectSourcePreview(path: "/", kind: nil, depth: 1, refusal: ProjectSourceGuard.Refusal.wholeDisk.message))])
        #expect(await h.engine.handle(.previewProjectSource(path: "/", depth: 2))
            == [.projectSourcePreview(ProjectSourcePreview(path: "/", kind: nil, depth: 2, refusal: ProjectSourceGuard.Refusal.wholeDisk.message))])
        #expect(await h.engine.handle(.previewProjectSource(path: "~/code", kind: .project, depth: nil))
            == [.projectSourcePreview(ProjectSourcePreview(path: "~/code", kind: .project, depth: 1, projectCount: 1, sampleNames: ["code"]))])
        #expect(await h.engine.handle(.browseDirectory(path: "~")) == [.directoryListing(DirectoryListing(path: "~", names: ["code"]))])
        #expect(try stored(h).count == 1)
    }

    @Test func refusalsAreAnsweredAndNothingIsSaved() async throws {
        let (h, tree) = try await rig()
        defer { h.cleanup(); tree.cleanup() }
        try tree.folder("code")
        #expect(await h.engine.handle(.addProjectSource(path: "/etc")) == [.error(ProjectSourceGuard.Refusal.system.message)])
        // The home folder needs the user's confirmation.
        #expect(await h.engine.handle(.addProjectSource(path: "~"))
            == [.error(ProjectSourceGuard.Refusal.unconfirmedHome.message)])
        #expect(await h.engine.handle(.previewProjectSource(path: "~")).first.map { message in
            if case .projectSourcePreview(let preview) = message { return preview.needsConfirmation }
            return false
        } == true)
        #expect(try stored(h).count == 1)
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
        try tree.folder("code")
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setPresence(.remote(key: laptop.raw))
        let add = ClientMessage.addProjectSource(path: "~/code", kind: nil, depth: 1)
        #expect(await h.engine.handle(add, client: client) == [.error(PresenceGate.Refusal.missing.message)])
        let proof = try laptop.proof(.addSource(path: "~/code", kind: nil, depth: 1), at: h.clock.now)
        let signed = ClientMessage.addProjectSource(path: "~/code", kind: nil, depth: 1, proof: proof)
        #expect(await h.engine.handle(signed, client: client).count == 2)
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
        let plain = try tree.folder("plain")
        _ = await h.engine.handle(.addProjectSource(path: plain.path, kind: .project))
        let start = ClientMessage.startSession(projectPath: plain.path, prompt: nil, isolation: .worktree)
        #expect(await h.engine.handle(start) == [.error(HostEngine.worktreeNeedsGit)])
    }
}
