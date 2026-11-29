import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// W4-ROOTS on the client: the add flow asks the Studio for folder names and a preview as
/// the path is typed, sends an add only for what the Studio previewed, signs it on a laptop,
/// and closes once the Studio's new list arrives.
@MainActor
struct ProjectSourcesModelTests {
    let sent = SentMessages()

    private func model(signer: FakePresenceSigner? = nil, connected: Bool = true) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.projectSources.settle = nil
        if connected { model.apply(.connected) }
        return model
    }

    private func preview(_ path: String, kind: ProjectSourceKind? = .folder, depth: Int = 1, count: Int = 2,
                         confirm: Bool = false, refusal: String? = nil) -> ServerMessage {
        .projectSourcePreview(ProjectSourcePreview(
            path: path, kind: kind, depth: depth, projectCount: count, sampleNames: ["a", "b"],
            needsConfirmation: confirm, refusal: refusal))
    }

    @Test func typingAsksForNamesOncePerFolderAndAPreviewEachTime() {
        let model = model()
        let sources = model.projectSources
        sources.load()
        sources.draftPath = "~/x" // not adding yet: nothing asked
        sources.beginAdding()
        sources.draftPath = "~/code"
        sources.draftPath = "~/cod"
        sources.draftDepth = 2
        sources.draftKind = .project
        sources.beginAdding() // already open: only focuses again
        #expect(sent.all == [
            .listProjectSources,
            .browseDirectory(path: "~"), .previewProjectSource(path: "~/x", kind: nil, depth: 1),
            .previewProjectSource(path: "~/code", kind: nil, depth: 1),
            .previewProjectSource(path: "~/cod", kind: nil, depth: 1),
            .previewProjectSource(path: "~/cod", kind: nil, depth: 2),
            .previewProjectSource(path: "~/cod", kind: .project, depth: 2),
        ])
        #expect(sources.focusToken == 2)
        sources.draftPath = "nothing"
        sources.draftPath = ""
        #expect(sent.all.count == 8) // "nothing" is previewed (and refused there); "" is not
    }

    @Test func suggestionsCompleteTheLastPart() {
        let model = model()
        let sources = model.projectSources
        sources.beginAdding()
        _ = sources.apply(.directoryListing(DirectoryListing(path: "~", names: ["code", "Clients", "cad", "docs"])))
        sources.draftPath = "~/c"
        #expect(sources.suggestions == ["code", "Clients", "cad"])
        sources.draftPath = "~/code"
        #expect(sources.suggestions.isEmpty) // typed in full
        sources.draftPath = "~/c"
        sources.choose("cad")
        #expect(sources.draftPath == "~/cad/")
        #expect(sources.suggestions.isEmpty) // another folder's names are not shown
        sources.draftPath = "nothing"
        sources.choose("x")
        #expect(sources.draftPath == "nothing")
        let root = ProjectSourcesModel.split("/")
        #expect(root?.parent == "/" && root?.partial == "")
        let volume = ProjectSourcesModel.split("/Volumes/W")
        #expect(volume?.parent == "/Volumes" && volume?.partial == "W")
        sources.draftPath = "/V"
        sources.choose("Volumes")
        #expect(sources.draftPath == "/Volumes/")
    }

    @Test func onlyWhatTheStudioPreviewedCanBeAdded() {
        let model = model()
        let sources = model.projectSources
        sources.beginAdding()
        sources.draftPath = "~/code/"
        #expect(!sources.canSubmit && sources.currentPreview == nil)
        model.apply(preview("~/other"))
        #expect(sources.currentPreview == nil)
        model.apply(preview("~/code", refusal: "no"))
        #expect(!sources.canSubmit)
        model.apply(preview("~/code", depth: 2))
        #expect(sources.currentPreview == nil) // asked for depth 1
        model.apply(preview("~/code", kind: .project, depth: 1))
        sources.draftKind = .folder
        #expect(sources.currentPreview == nil) // a project was previewed, a folder is asked
        sources.draftKind = .project
        sources.draftDepth = 2
        #expect(sources.currentPreview != nil) // a single project has no depth
        model.apply(preview("~", confirm: true))
        sources.draftKind = nil
        sources.draftDepth = 1
        sources.draftPath = "~"
        #expect(!sources.canSubmit)
        sources.confirmsHome = true
        #expect(sources.canSubmit)
        model.addProjectSource()
        #expect(sent.all.last == .addProjectSource(path: "~", kind: .folder, depth: 1, confirmHome: true, proof: nil))
        #expect(sources.isSubmitting && !sources.canSubmit)
        model.addProjectSource() // in flight: nothing more
        #expect(sources.submission() == nil)
        // The Studio's new list closes the flow.
        model.apply(.projectSources([ProjectSourceStatus(source: ProjectSource(path: "~"), projectCount: 4)]))
        #expect(!sources.isAdding && sources.draftPath == ProjectSourcesModel.initialPath && sources.statuses?.count == 1)
    }

    @Test func aRefusedAddStaysOpenWithTheReason() {
        let model = model()
        let sources = model.projectSources
        sources.beginAdding()
        sources.draftPath = "~/code"
        model.apply(preview("~/code"))
        model.addProjectSource()
        model.apply(.error("That folder is already a project source."))
        #expect(sources.isAdding && !sources.isSubmitting)
        #expect(sources.submitError == "That folder is already a project source.")
        #expect(model.toast == nil)
        // Another error, with nothing in flight, is a toast as before.
        model.apply(.error("boom"))
        #expect(model.toast?.message == "boom")
        #expect(!sources.apply(.pong(nonce: 1)))
        sources.cancelAdding()
        #expect(sources.submitError == nil && sources.preview == nil && sources.listing == nil)
    }

    @Test func offlineNothingIsSent() {
        let model = model(connected: false)
        model.addProjectSource()
        model.removeProjectSource("~/code")
        #expect(sent.all.isEmpty)
        #expect(model.projectSources.submitError == AppModel.sourcesOfflineMessage)
    }

    @Test func aLaptopSignsEveryChange() async {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        let sources = model.projectSources
        sources.beginAdding()
        sources.draftPath = "~/code"
        model.apply(preview("~/code"))
        model.addProjectSource()
        model.removeProjectSource("~/old")
        // Confirmed first; sent once its Undo toast goes.
        #expect(await eventually { model.toast?.canUndo == true })
        model.dismissToast()
        #expect(await eventually { sent.all.count == 5 })
        #expect(signer.signed == [.addSource(path: "~/code", kind: .folder, depth: 1), .removeSource(path: "~/old")])
        guard case .addProjectSource(_, _, _, _, let proof)? = sent.all.first(where: {
            if case .addProjectSource = $0 { return true } else { return false }
        }) else { Issue.record("no add"); return }
        #expect(proof != nil)
        #expect(sent.all.contains { if case .removeProjectSource(_, let proof) = $0 { proof != nil } else { false } })
    }

    /// The user's report: a source added in Settings brought no projects to New Session.
    /// New Session asks for the list every time it opens, and a pushed list replaces it.
    @Test func aRemovedSourceLeavesAtOnceAndIsSentWhenItsUndoToastGoes() {
        let model = model()
        let sources = model.projectSources
        let listed = [ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 3),
                      ProjectSourceStatus(source: ProjectSource(path: "~/old"), projectCount: 1)]
        model.apply(.projectSources(listed))
        model.removeProjectSource("~/old")
        #expect(sources.shownFolderSources.map(\.source.path) == ["~/code"])
        #expect(model.toast?.message == "Removed ~/old from project sources")
        #expect(!sent.all.contains { if case .removeProjectSource = $0 { true } else { false } })
        // Undo puts it back and sends nothing.
        model.undoToast()
        #expect(sources.shownFolderSources.count == 2)
        #expect(!sent.all.contains { if case .removeProjectSource = $0 { true } else { false } })
        // Again, and this time the toast goes: sent, and still hidden until the Studio's list drops it.
        model.removeProjectSource("~/old")
        model.apply(.projectSources(listed))
        #expect(sources.shownFolderSources.count == 1)
        model.dismissToast()
        #expect(sent.all.last == .removeProjectSource(path: "~/old", proof: nil))
        #expect(sources.hiddenPaths == ["~/old"])
        model.apply(.projectSources([listed[0]]))
        #expect(sources.hiddenPaths.isEmpty)
        #expect(sources.shownFolderSources.count == 1)
    }

    @Test func newSessionAlwaysListsProjectsAfresh() {
        let model = model()
        model.apply(.projects([ProjectInfo(name: "app", path: "/u/code/app")]))
        model.beginNewSession()
        #expect(sent.all == [.listProjects])
        model.cancelNewSession()
        model.apply(.projects([
            ProjectInfo(name: "app", path: "/u/code/app"), ProjectInfo(name: "followme", path: "/u/cad/followme", hasGit: false),
        ]))
        #expect(model.projectChoices.map(\.name) == ["app", "followme"])
        #expect(model.projectChoices.map(\.hasGit) == [true, false])
    }

    @Test func otherPlacesAskSettingsToOpenTheFlow() {
        let model = model()
        model.requestAddProjectSource()
        #expect(model.projectSources.isAdding && model.projectSources.pendingOpen)
        #expect(model.projectSources.consumeOpenRequest())
        #expect(!model.projectSources.consumeOpenRequest())
    }

    @Test func typingSettlesBeforeTheStudioIsAsked() async {
        let model = model()
        let sources = model.projectSources
        sources.settle = .milliseconds(30)
        sources.beginAdding()
        sources.draftPath = "~/a"
        sources.draftPath = "~/ab"
        #expect(await eventually { sent.all.count == 2 })
        #expect(sent.all == [.browseDirectory(path: "~"), .previewProjectSource(path: "~/ab", kind: nil, depth: 1)])
        sources.draftPath = "~/abc"
        sources.cancelAdding()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(sent.all.count == 2)
    }
}
