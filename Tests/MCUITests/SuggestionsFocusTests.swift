import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// From the G7 review: the keyboard is never left nowhere, a shown command is sent only as it
/// was shown, a refusal brings back only its own rows, and nothing waits forever.
@MainActor
@Suite(.testWindows)
struct SuggestionsFocusTests {
    typealias S = SuggestionFixtures
    let sent = SentMessages()

    final class Clock: @unchecked Sendable {
        var now = Fixtures.now
    }

    func makeModel(signer: FakePresenceSigner? = nil) -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        return model
    }

    func changed(_ item: Suggestion, facts: String, command: [String]) -> Suggestion {
        Suggestion(
            id: item.id, kind: item.kind, subject: item.subject, projectPath: item.projectPath, title: item.title,
            detail: item.detail, urgency: item.urgency, facts: facts, action: .runUpdate(command: command),
            firstSeen: item.firstSeen)
    }

    // MARK: The keyboard

    @Test func theLastDismissalGivesTheKeyboardBackToTheWindow() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.suggestions.keyboardChanged(true)
        let blur = model.blurToken
        model.handleSuggestionKey(.dismiss, in: model.suggestions)
        #expect(model.suggestions.hasKeyboard)
        #expect(model.blurToken == blur, "a row is left: the list keeps the keyboard")
        model.handleSuggestionKey(.dismiss, in: model.suggestions)
        #expect(!model.suggestions.hasKeyboard)
        #expect(model.blurToken == blur + 1, "the window takes the keyboard back")
    }

    @Test func aFeedThatEmptiesTheListGivesTheKeyboardBack() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.suggestions.keyboardChanged(true)
        let blur = model.blurToken
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        #expect(!model.suggestions.hasKeyboard)
        #expect(model.blurToken == blur + 1)
        // Without the keyboard, an empty list asks nothing of the window.
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        #expect(model.blurToken == blur + 1)
    }

    @Test func aNotificationsRowTakesTheKeyboardOnlyWhenItIsListed() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.showSuggestion("unknown:id")
        #expect(!model.suggestions.hasKeyboard)
        model.showSuggestion(S.rg.id)
        #expect(model.suggestions.hasKeyboard)
        model.suggestions.keyboardChanged(false)
        #expect(!model.suggestions.hasKeyboard)
    }

    /// The real window: the list takes the keyboard (a notification's row), then the window
    /// takes it back; the list lets go too, so it is never half-focused. Its last row leaving
    /// does the same.
    @Test(.timeLimit(.minutes(15))) func theWindowTakingTheKeyboardLeavesTheListUnfocused() async throws {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm], more: 0, mutes: []))
        model.show(.home)
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        // Each wait ends as soon as what it waits for holds, and turns the run loop while it
        // waits (`settled`): under a busy main actor every resume queues, so a fixed count of
        // sleeps outlasted the time limit, and the window's updates waited for the run loop.
        // The root takes the keyboard from the window first (`RootView.focusKeyboard`).
        #expect(await Self.settled { window.firstResponder.map { $0 !== window } ?? false })
        let root = window.firstResponder
        // Then the list takes it from the root: its view, not only the store, has it.
        model.showSuggestion(S.rg.id)
        #expect(await Self.settled { model.suggestions.hasKeyboard && window.firstResponder !== root })
        // Nothing takes it back: a check that something does not happen, so one short wait.
        try await Task.sleep(for: .milliseconds(800))
        #expect(model.suggestions.hasKeyboard, "the list holds the keyboard it was given")
        #expect(!model.rootTakesKeyboard || window.firstResponder != nil)
        model.blurToken += 1
        #expect(await Self.settled { !model.suggestions.hasKeyboard })
        #expect(!model.suggestions.hasKeyboard, "the list let go when the window took the keyboard")
        #expect(window.firstResponder != nil)

        model.showSuggestion(S.npm.id)
        #expect(await Self.settled { model.suggestions.hasKeyboard })
        let blur = model.blurToken
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        #expect(await Self.settled { !model.suggestions.hasKeyboard && model.blurToken == blur + 1 })
        #expect(!model.suggestions.hasKeyboard)
        #expect(model.blurToken == blur + 1)
        #expect(window.firstResponder != nil)
    }

    // MARK: What the second Return sends

    @Test func aFeedChangeBetweenTheTwoReturnsPutsTheCommandAway() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.codex], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(model.suggestions.armed == S.rg.id)
        // The same feed again: nothing the person saw changed.
        model.apply(.suggestions(items: [S.rg, S.codex], more: 0, mutes: []))
        #expect(model.suggestions.armed == S.rg.id)
        // Newer versions arrive while the command is shown: it is put away, nothing is sent.
        let newer = changed(S.rg, facts: "14.1.0->14.2.0", command: SuggestionFixtures.brew)
        model.apply(.suggestions(items: [newer, S.codex], more: 0, mutes: []))
        #expect(model.suggestions.armed == nil)
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.isEmpty, "the second Return only shows the new command")
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all == [.runSuggestedUpdate(id: S.rg.id, facts: "14.1.0->14.2.0")])

        model.suggestionKey(.act, on: S.codex.id, in: model.suggestions)
        let codex = Suggestion(
            id: S.codex.id, kind: .agentUpdate, subject: "codex", projectPath: nil, title: S.codex.title, detail: "",
            urgency: .info, facts: "0.172.1->0.172.4", action: .updateAgent(.codex), firstSeen: S.codex.firstSeen)
        model.apply(.suggestions(items: [codex], more: 0, mutes: []))
        #expect(model.suggestions.armed == nil)
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        #expect(model.suggestions.armed == nil)
    }

    // MARK: Refusals and waiting

    @Test func aRefusalBringsBackOnlyTheRowsItsRequestHid() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm, S.docker], more: 0, mutes: []))
        model.suggestionKey(.dismiss, on: S.rg.id, in: model.suggestions)
        model.suggestionKey(.snoozeDay, on: S.docker.id, in: model.suggestions)
        model.muteSuggestion(SuggestionRowModel(S.npm), wholeKind: false, in: model.suggestions)
        #expect(model.suggestions.rows.isEmpty)
        model.apply(.failure(HostError(.unknownItem, message: "unknown suggestion", subject: HostErrorSubject(request: "dismissSuggestion"))))
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id])
        model.apply(.failure(HostError(.invalid, message: "invalid subject", subject: HostErrorSubject(request: "muteSuggestions"))))
        #expect(model.suggestions.rows.map(\.id) == [S.rg.id, S.npm.id])
        model.apply(.failure(HostError(.invalid, message: "x", subject: HostErrorSubject(request: "dismissSuggestion"))))
        #expect(model.suggestions.rows.count == 2, "nothing more to bring back")
    }

    @Test(.timeLimit(.minutes(15))) func anUnansweredUpdateIsLetGo() async {
        let clock = Clock()
        let store = SuggestionsStore()
        store.clock = { clock.now }
        store.apply(items: [S.rg, S.npm], more: 0, mutes: [])
        _ = store.key(.act)
        _ = store.key(.act)
        #expect(store.runs[S.rg.id]?.phase == .starting)
        clock.now = Fixtures.now.addingTimeInterval(30)
        store.noteSent(S.rg.id)
        store.noteSent(S.npm.id)
        clock.now = Fixtures.now.addingTimeInterval(80)
        store.expireStarts()
        #expect(store.runs[S.rg.id]?.phase == .starting, "the wait counts from the send, after Touch ID")
        clock.now = Fixtures.now.addingTimeInterval(91)
        store.apply(items: [S.rg, S.npm], more: 0, mutes: [])
        #expect(store.runs[S.rg.id] == nil, "the row offers its update again")
        // Through the model's clock tick too.
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.suggestions.clock = { Fixtures.now.addingTimeInterval(61) }
        model.tick()
        #expect(model.suggestions.runs[S.rg.id] == nil)
    }

    @Test(.timeLimit(.minutes(15))) func openSoftwareUpdateIsSentOnceAtATime() async {
        let clock = Clock()
        let model = makeModel()
        model.suggestions.clock = { clock.now }
        model.apply(.suggestions(items: [S.macOS], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.count == 1)
        model.apply(.failure(HostError(.failed, message: "Software Update could not be opened",
                                       subject: HostErrorSubject(request: "openSoftwareUpdate"))))
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.count == 2, "a refusal lets it be asked again")
        clock.now = Fixtures.now.addingTimeInterval(6)
        model.handleSuggestionKey(.act, in: model.suggestions)
        #expect(sent.all.count == 3, "and so does time")

        let declining = FakePresenceSigner()
        declining.declines = true
        let laptop = makeModel(signer: declining)
        laptop.apply(.suggestions(items: [S.macOS], more: 0, mutes: []))
        laptop.handleSuggestionKey(.act, in: laptop.suggestions)
        await confirmed(laptop)
        #expect(laptop.suggestions.softwareUpdateSentAt == nil, "a declined Touch ID prompt sent nothing")
        #expect(sent.all.count == 3)
    }

    /// Waits by polls (`eventually`) and turns the main run loop in each. SwiftUI applies a
    /// window's updates, and runs its `onChange` actions, as the run loop is about to wait;
    /// in a whole-target run the main queue is rarely empty, and those updates waited past
    /// every poll until the run ended.
    static func settled(_ condition: () -> Bool) async -> Bool {
        await eventually {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            return condition()
        }
    }

    @Test func progressReachesTheProjectPageToo() {
        let model = Models.projectPage(state: ProjectSupervisorState(
            projectPath: ProjectFixtures.path, summary: nil, ideas: [], thread: [], busy: false, suggestions: [S.env]))
        model.apply(.updateProgress(id: S.env.id, state: .failed(status: 2), logTail: "x\n"))
        #expect(model.projectFeed?.runs[S.env.id]?.result == "Failed · exit status 2")
        #expect(model.suggestions.runs[S.env.id]?.result == "Failed · exit status 2")
        model.projectFeed?.applyProgress(id: S.env.id, state: .running, logTail: "")
        model.tick()
    }
}
