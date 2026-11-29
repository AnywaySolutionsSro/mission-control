import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// OLD3 review round 1: project source errors match their path and their kind (add or
/// removal); a project's supervisor run failure reaches that project's page; quiet errors
/// are only those of a per-session panel's request. Driven through the real actions.
@MainActor
struct HostErrorSourcesUITests {
    typealias P = ProjectListModelTests
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.projectSources.settle = nil
        model.apply(.connected)
        model.apply(.projectSources(P.statuses))
        return model
    }

    func failure(_ request: String, path: String, _ message: String = "refused") -> ServerMessage {
        .failure(HostError(.refused, message: message, subject: HostErrorSubject(request: request, path: path)))
    }

    @Test func anAddsRefusalIsTakenOnlyForItsOwnPath() {
        let model = makeModel()
        let sources = model.projectSources
        model.addProject(P.web.path)
        #expect(sent.all.last == .addProjectSource(path: P.web.path, kind: .project, depth: 1))
        // Another path's refusal, or a removal's of the same path, is not this add's.
        model.apply(failure(RequestName.addProjectSource, path: P.app.path, "not yours"))
        #expect(sources.addingProject == P.web.path)
        #expect(model.toast?.message == "not yours")
        model.dismissToast()
        model.apply(failure(RequestName.removeProjectSource, path: P.web.path, "not a removal"))
        #expect(sources.addingProject == P.web.path)
        model.dismissToast()
        model.apply(failure(RequestName.addProjectSource, path: P.web.path, "That’s a git worktree."))
        #expect(sources.addingProject == nil)
        #expect(sources.projectError == "That’s a git worktree.")
        #expect(model.toast == nil)
    }

    @Test func aRemovalsRefusalIsTakenOnlyForItsOwnPath() {
        let model = makeModel()
        let sources = model.projectSources
        model.removeProject(P.explicit)
        #expect(sent.all.last == .removeProjectSource(path: "~/code/site"))
        model.apply(failure(RequestName.removeProjectSource, path: "~/code/other"))
        #expect(sources.pendingRemoval != nil)
        model.dismissToast()
        model.apply(failure(RequestName.removeProjectSource, path: "~/code/site", "in use"))
        #expect(sources.pendingRemoval == nil)
        #expect(sources.projectError == "in use")
    }

    @Test func aFailedSourceRemovalRestoresOnlyItsOwnSource() {
        let model = makeModel()
        let sources = model.projectSources
        for path in ["~/code", "~/work"] {
            sources.hide(path)
            sources.removalSent(path)
        }
        model.apply(failure(RequestName.removeProjectSource, path: "~/work", "locked"))
        #expect(sources.hiddenPaths == ["~/code"])
        #expect(sources.removalsInFlight == ["~/code"])
        #expect(sources.submitError == "locked")
        // The reason still shows: it came from an Undo toast's removal.
        #expect(model.toast?.message == "locked")
    }

    @Test func aSourceAddsRefusalNeedsTheSubmittedPath() {
        let model = makeModel()
        let sources = model.projectSources
        sources.beginAdding()
        sources.draftPath = "~/code"
        model.apply(.projectSourcePreview(ProjectSourcePreview(
            path: "~/code", kind: .folder, depth: 1, projectCount: 2, sampleNames: ["a"], needsConfirmation: false,
            refusal: nil)))
        model.addProjectSource()
        #expect(sources.isSubmitting)
        model.apply(failure(RequestName.addProjectSource, path: "~/elsewhere"))
        #expect(sources.isSubmitting)
        model.apply(failure(RequestName.addProjectSource, path: "~/code", "already a source"))
        #expect(!sources.isSubmitting && sources.submitError == "already a source")
    }

    @Test func aProjectRunFailureReachesThatProjectsPage() throws {
        let model = Models.projectPage()
        let page = try #require(model.projectPage)
        let run = { (path: String) in
            ServerMessage.failure(HostError(.failed, message: "supervisor: boom", subject: HostErrorSubject(path: path)))
        }
        model.apply(run("/elsewhere"))
        #expect(page.runFailure == nil)
        model.apply(run(ProjectFixtures.path))
        #expect(page.runFailure == "supervisor: boom")
        #expect(ProjectSupervisorColumn.status(page) == "Last run failed: supervisor: boom")
        // A request's answer naming the path is not a run's failure.
        page.apply(ProjectFixtures.state())
        model.apply(.failure(HostError(.failed, message: "x", subject: HostErrorSubject(request: "requestIdeas", path: ProjectFixtures.path))))
        #expect(page.runFailure == "supervisor: boom")
        // The next run clears it.
        page.apply(ProjectFixtures.state(busy: true))
        #expect(page.runFailure == nil)
        #expect(ProjectSupervisorColumn.status(page) == "Supervisor is working…")
        page.apply(ProjectFixtures.state())
        #expect(ProjectSupervisorColumn.status(page) == nil)
    }

    @Test func onlyAPanelRequestForAGoneSessionIsQuiet() {
        let model = makeModel()
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.noteGone(["s-7f3a"])
        let gone = { (request: String) in
            ServerMessage.failure(HostError(
                .unknownSession, message: "unknown session", subject: HostErrorSubject(request: request, sessionId: "s-7f3a")))
        }
        model.apply(gone("listChanges"))
        #expect(model.toast == nil)
        model.apply(gone("interrupt"))
        // Not quiet: it says the interrupt did nothing, and why (U11).
        #expect(model.toast?.message == "Couldn't interrupt atelier-7f3a: unknown session")
    }

    @Test func theQuietRequestsAreThoseThePanelsScope() {
        let scoped: [ClientMessage] = [
            .listArtifacts(sessionId: "s"), .pinArtifact(sessionId: "s", relativePath: "a"),
            .unpinArtifact(sessionId: "s", relativePath: "a"),
            .readArtifactChunk(sessionId: "s", artifactId: "a", offset: 0, length: 1),
            .prepareArtifactDownload(sessionId: "s", artifactId: "a"), .watchPorts(sessionId: "s"),
            .listChanges(sessionId: "s", base: .head), .fileDiff(sessionId: "s", path: "p", base: .head),
            .readFile(sessionId: "s", path: "p", startLine: 1), .gitStatus(target: .session(id: "s")),
            .previewGitAction(target: .session(id: "s"), action: .push), .renameSession(sessionId: "s", title: nil),
        ]
        #expect(scoped.allSatisfy { AppModel.scope(of: $0) == "s" })
        #expect(Set(scoped.map(\.requestName)) == AppModel.scopedRequests)
    }
}
