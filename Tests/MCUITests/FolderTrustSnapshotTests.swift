import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// CDX1: New session with Codex in a folder Codex does not trust, in dark and light: the note
/// under Allow everything, the confirmation of **Trust this folder in Codex**, a start the host
/// refused (the draft kept), and Resume.
@MainActor
@Suite(.snapshots(record: .missing))
struct FolderTrustSnapshotTests {
    static let sheet = CGSize(width: 620, height: 860)
    static let path = FolderTrustClientTests.path

    func model() -> AppModel {
        let model = AgentFixtures.model()
        model.apply(hostFeatures: [.structuredSessions, .structuredErrors, .folderTrust, .startOutcomes])
        return model
    }

    func composing(_ model: AppModel, mode: PermissionMode = .bypass) {
        model.beginNewSession()
        model.chooseProject(Self.path)
        model.chooseAgent(.codex)
        model.choosePermissionMode(mode)
        model.newSessionName = "Grid polish"
        model.newSessionPrompt = "Tidy the gallery grid spacing"
        model.goToNewSessionStep(.permissions)
    }

    @Test func untrustedFolder() {
        let model = model()
        composing(model)
        model.apply(FolderTrustClientTests.trust(.untrusted))
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-untrusted")
    }

    @Test func trustConfirmation() {
        let model = model()
        composing(model)
        model.apply(FolderTrustClientTests.trust(.untrusted))
        model.beginTrustFolder()
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-confirm")
    }

    @Test func trustCouldNotBeRead() {
        let model = model()
        composing(model)
        model.apply(FolderTrustClientTests.trust(.unknown, failure: "Codex is not installed or not signed in on the Studio."))
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-unreadable")
    }

    @Test func startRefusedKeepsTheDraft() {
        let model = model()
        composing(model, mode: .rules)
        model.goToNewSessionStep(.prompt)
        model.submitNewSession()
        model.apply(.failure(HostError(
            .failed, message: "Codex doesn't trust ~/code/atelier, so it refuses Allow everything there.",
            subject: HostErrorSubject(request: RequestName.startSession, path: Self.path), reason: .untrustedFolder)))
        model.newSessionPermissionMode = .bypass
        model.apply(FolderTrustClientTests.trust(.untrusted))
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-start-refused")
    }

    @Test func aNewWorktreeAndAFailedTrust() {
        let model = model()
        composing(model)
        model.apply(FolderTrustClientTests.trust(.trusted))
        model.git.newSessionIsolation = .worktree
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-worktree")
        let failed = self.model()
        composing(failed)
        failed.apply(FolderTrustClientTests.trust(.untrusted, failure: "Codex did not record that it trusts this folder."))
        assertAppearances(of: NewSessionSheet(model: failed), size: Self.sheet, named: "trust-not-recorded")
    }

    /// Checking and asking show a spinner: rendered, not compared (it moves).
    @Test func checkingAndAskingRender() {
        let model = model()
        composing(model)
        #expect(model.newSessionBypassBlock == .checking)
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: model)), size: Self.sheet) != nil)
        model.apply(FolderTrustClientTests.trust(.untrusted))
        model.beginTrustFolder()
        model.confirmTrustFolder()
        #expect(model.newSessionTrust?.isRecording == true)
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: model)), size: Self.sheet) != nil)
    }

    /// A start or resume waiting for the Studio's answer: its button says so.
    @Test func aPendingStartAndResumeRender() {
        let model = model()
        composing(model, mode: .rules)
        model.submitNewSession()
        #expect(model.newSessionStarting)
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: model)), size: Self.sheet) != nil)
        let resuming = self.model()
        resuming.beginResume(projectPath: Self.path)
        resuming.apply(.conversations(projectPath: Self.path, items: AgentFixtures.conversations))
        resuming.newSessionPermissionMode = .rules
        resuming.submitNewSession()
        #expect(resuming.newSessionStarting && resuming.newSessionMode == .resume)
        #expect(renderPNG(NSHostingController(rootView: NewSessionSheet(model: resuming)), size: Self.sheet) != nil)
    }

    @Test func resumeInAnUntrustedFolder() {
        let model = model()
        model.beginResume(projectPath: Self.path)
        model.apply(.conversations(projectPath: Self.path, items: AgentFixtures.conversations))
        model.newSessionPermissionMode = .bypass
        model.goToNewSessionStep(.permissions)
        model.apply(FolderTrustClientTests.trust(.untrusted))
        assertAppearances(of: NewSessionSheet(model: model), size: Self.sheet, named: "trust-resume")
    }
}
