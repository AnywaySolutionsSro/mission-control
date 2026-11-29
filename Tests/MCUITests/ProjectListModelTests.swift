import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// P1 on the client: the Studio's explicit projects and its suggestions, added in one
/// keystroke, removed with an undo, and signed on a laptop like every other change.
@MainActor
struct ProjectListModelTests {
    let sent = SentMessages()

    static let app = ProjectInfo(name: "app", path: "/Users/me/code/app")
    static let web = ProjectInfo(name: "web", path: "/Users/me/code/web")
    static let api = ProjectInfo(name: "api", path: "/Users/me/work/api")
    static let explicit = ProjectSourceStatus(source: ProjectSource(path: "~/code/site", kind: .project), projectCount: 1)
    static let statuses = [
        ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 2, suggestions: [app, web]),
        explicit,
        // A suggestion two sources offer is listed once.
        ProjectSourceStatus(source: ProjectSource(path: "~/work"), projectCount: 2, suggestions: [api, app]),
    ]

    private func model(signer: FakePresenceSigner? = nil, connected: Bool = true) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.projectSources.settle = nil
        if connected { model.apply(.connected) }
        model.apply(.projectSources(Self.statuses))
        return model
    }

    private func key(_ key: KeyEquivalent, _ modifiers: EventModifiers = []) -> KeyInput {
        KeyInput(FakeKeyPress(key: key, modifiers: modifiers))
    }

    @Test func theListSplitsIntoProjectsSourcesAndSuggestions() {
        let sources = model().projectSources
        #expect(sources.explicitProjects == [Self.explicit])
        #expect(sources.folderSources.map(\.source.path) == ["~/code", "~/work"])
        #expect(sources.projectSuggestions == [Self.api, Self.app, Self.web])
        #expect(ProjectSourcesModel.name(of: Self.explicit) == "site")
    }

    @Test func oneKeystrokeAddsTheHighlightedSuggestionAndTheHighlightStays() {
        let model = model()
        let sources = model.projectSources
        #expect(model.handleSuggestionKey(key(.downArrow)))
        #expect(model.handleSuggestionKey(key("j")))
        #expect(model.handleSuggestionKey(key("j"))) // at the end: stays
        #expect(sources.highlightedSuggestion == 2)
        #expect(model.handleSuggestionKey(key(.upArrow)) && model.handleSuggestionKey(key("k")))
        #expect(model.handleSuggestionKey(key("k")))
        #expect(sources.highlightedSuggestion == 0)
        #expect(!model.handleSuggestionKey(key("x")))
        #expect(!model.handleSuggestionKey(key(.return, .command)))
        #expect(model.handleSuggestionKey(key(.return)))
        #expect(sent.all.last == .addProjectSource(path: Self.api.path, kind: .project, depth: 1))
        #expect(sources.addingProject == Self.api.path)
        // A second press while it is in flight sends nothing more.
        #expect(model.handleSuggestionKey(key("a")))
        #expect(sent.all.filter { if case .addProjectSource = $0 { true } else { false } }.count == 1)
        // The Studio's answer: the row is gone, the highlight keeps its place on the next one.
        let after = [
            ProjectSourceStatus(source: ProjectSource(path: "~/code"), projectCount: 2, suggestions: [Self.app, Self.web]),
        ]
        model.apply(.projectSources(after))
        #expect(sources.addingProject == nil && sources.highlightedSuggestion == 0)
        sources.highlight(5)
        #expect(sources.highlightedSuggestion == 1)
        model.apply(.projectSources([]))
        #expect(sources.highlightedSuggestion == 0)
        #expect(model.handleSuggestionKey(key(.return))) // nothing to add: still taken, nothing sent
        #expect(sent.all.last == .addProjectSource(path: Self.api.path, kind: .project, depth: 1))
    }

    @Test func aRefusedAddSaysWhyAndOtherErrorsPassBy() {
        let model = model()
        let sources = model.projectSources
        model.addProject(Self.web.path)
        model.apply(.error("That’s a git worktree of another project: add the project itself."))
        #expect(sources.addingProject == nil)
        #expect(sources.projectError == "That’s a git worktree of another project: add the project itself.")
        #expect(model.toast == nil)
        model.apply(.error("something else"))
        #expect(model.toast?.message == "something else")
        model.addProject(Self.web.path)
        #expect(sources.projectError == nil)
    }

    @Test func removingOffersAnUndoThatAddsItBack() {
        let model = model()
        let sources = model.projectSources
        model.removeProject(Self.explicit)
        #expect(sent.all.last == .removeProjectSource(path: "~/code/site"))
        #expect(sources.removed == Self.explicit.source)
        model.undoProjectRemoval()
        #expect(sent.all.last == .addProjectSource(path: "~/code/site", kind: .project, depth: 1))
        #expect(sources.removed == nil)
        model.undoProjectRemoval() // nothing left to undo
        #expect(sent.all.count == 2)
        model.removeProject(Self.explicit)
        sources.dismissUndo()
        #expect(sources.removed == nil)
    }

    @Test func offlineNothingIsSent() {
        let model = model(connected: false)
        model.addProject(Self.app.path)
        model.removeProject(Self.explicit)
        #expect(sent.all.isEmpty)
        #expect(model.projectSources.projectError == AppModel.sourcesOfflineMessage)
        #expect(model.projectSources.removed == nil)
    }

    @Test func aLaptopSignsEachChange() async {
        let signer = FakePresenceSigner()
        let model = model(signer: signer)
        model.addProject(Self.app.path)
        #expect(await eventually { sent.all.count == 1 })
        guard case .addProjectSource(_, _, _, _, let proof)? = sent.all.last else {
            Issue.record("no add"); return
        }
        #expect(proof != nil)
        #expect(signer.signed.last == .addSource(path: Self.app.path, kind: .project, depth: 1))
        model.removeProject(Self.explicit)
        #expect(await eventually { sent.all.count == 2 })
        #expect(signer.signed.last == .removeSource(path: "~/code/site"))
    }

    @Test func theSidebarAffordanceOpensTheSuggestions() {
        let model = model()
        let sources = model.projectSources
        model.requestProjectSuggestions()
        #expect(sources.pendingOpen && !sources.isAdding)
        #expect(sources.suggestionsFocusToken == 1)
        #expect(sources.consumeOpenRequest())
    }

    @Test func eachConnectionAsksForTheSources() {
        #expect(AppModel.connectRequests == [.listAgents, .listProjects, .listProjectSources])
    }
}
