import AppKit
import MCHost
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The feed as drawn: quiet when empty, "N more" under the rows, a shown command with what
/// runs with it, a streaming log and its result, and Settings' mutes.
@MainActor
struct SuggestionsFeedTests {
    typealias S = SuggestionFixtures
    let sent = SentMessages()
    static let size = CGSize(width: 520, height: 560)

    func makeModel() -> AppModel {
        let model = Models.typical()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    func feed(_ model: AppModel, _ store: SuggestionsStore, showsWhenEmpty: Bool = true) -> some View {
        Canvas(alignment: .top) {
            SuggestionsFeed(model: model, store: store, showsWhenEmpty: showsWhenEmpty).frame(width: 460)
        }
    }

    @Test func theFeedIsEmptyStateQuietAndShowsNMore() {
        let model = makeModel()
        #expect(model.suggestions.rows.isEmpty && !model.suggestions.hasLoaded)
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        #expect(SuggestionsFeed.note(model.suggestions) == nil)
        assertAppearances(of: feed(model, model.suggestions), size: CGSize(width: 520, height: 160), named: "suggestions-empty")

        model.apply(.suggestions(items: [S.macOS, S.disk, S.env, S.rg, S.docker, S.codex, S.ideaItem], more: 12, mutes: []))
        #expect(SuggestionsFeed.note(model.suggestions) == "19")
        #expect(SuggestionsFeed.moreText(12) == "12 more, shown as you clear these")
        assertAppearances(of: feed(model, model.suggestions), size: Self.size, named: "suggestions-feed")
    }

    @Test func anUpdateShowsItsCommandThenItsLogThenItsResult() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm, S.codex], more: 0, mutes: []))
        model.handleSuggestionKey(.act, in: model.suggestions)
        model.suggestionKey(.act, on: S.codex.id, in: model.suggestions)
        #expect(model.suggestions.armed == S.codex.id)
        model.suggestionKey(.act, on: S.rg.id, in: model.suggestions)
        #expect(model.suggestions.armed == S.rg.id)
        assertAppearances(of: feed(model, model.suggestions), size: Self.size, named: "suggestions-confirm")
        #expect(SuggestionConfirmation.note(SuggestionRowModel(S.rg)).contains("The package’s own install scripts run too"))

        model.actOnSuggestion(S.rg.id, in: model.suggestions)
        #expect(sent.all.last == .runSuggestedUpdate(id: S.rg.id, facts: "14.1.0->14.1.1"))
        // Sent, not answered yet: "Starting…", and the keyboard's row drawn as selected.
        let starting = Canvas(alignment: .top) {
            SuggestionRow(model: model, store: model.suggestions, row: SuggestionRowModel(S.rg), isSelected: true, onTap: { _ in })
                .frame(width: 460)
        }
        assertAppearances(of: starting, size: CGSize(width: 520, height: 280), named: "suggestions-starting")
        let log = (1...14).map { "==> line \($0) of the update" }.joined(separator: "\n") + "\n"
        model.apply(.updateProgress(id: S.rg.id, state: .running, logTail: log))
        model.apply(.updateProgress(id: S.npm.id, state: .failed(status: 1), logTail: "npm ERR! code E404\n"))
        assertAppearances(of: feed(model, model.suggestions), size: Self.size, named: "suggestions-running")

        model.apply(.updateProgress(id: S.rg.id, state: .succeeded, logTail: log + "==> done\n"))
        model.apply(.suggestions(items: [S.npm, S.codex], more: 0, mutes: []))
        assertAppearances(of: feed(model, model.suggestions), size: Self.size, named: "suggestions-result")
    }

    @Test func aProjectPageShowsNothingWithNothingToSuggest() {
        let model = makeModel()
        let store = SuggestionsStore(projectPath: ProjectFixtures.path)
        store.apply(items: [], more: 0, mutes: [])
        let view = SuggestionsFeed(model: model, store: store, showsWhenEmpty: false)
        let host = NSHostingView(rootView: view.frame(width: 400))
        #expect(host.fittingSize.height == 0)
        store.apply(items: [S.env], more: 0, mutes: [])
        #expect(NSHostingView(rootView: view.frame(width: 400)).fittingSize.height > 0)
    }

    @Test func theFeedTakesItsOwnKeys() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm, S.docker], more: 0, mutes: []))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("octopod-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        model.suggestions.copy = SuggestionPasteboard(pasteboard: pasteboard).write
        let view = SuggestionsFeed(model: model, store: model.suggestions)
        view.take(S.npm.id)
        #expect(model.suggestions.selection == S.npm.id)
        #expect(view.handle(FakeKeyPress(key: "x", modifiers: [])) == .ignored)
        #expect(view.handle(FakeKeyPress(key: "j", modifiers: [])) == .handled)
        #expect(model.suggestions.selection == S.docker.id)
        #expect(view.handle(FakeKeyPress(key: .return, modifiers: [])) == .handled)
        #expect(pasteboard.string(forType: .string) == "brew upgrade --cask docker")
        assertAppearances(of: feed(model, model.suggestions), size: CGSize(width: 520, height: 300), named: "suggestions-copied")
        #expect(view.handle(FakeKeyPress(key: "k", modifiers: [])) == .handled)
        #expect(view.handle(FakeKeyPress(key: .return, modifiers: [])) == .handled)
        #expect(model.suggestions.armed == S.npm.id)
        let blur = model.blurToken
        #expect(view.handle(FakeKeyPress(key: .escape, modifiers: [])) == .handled)
        #expect(model.suggestions.armed == nil && model.blurToken == blur)
        #expect(view.handle(FakeKeyPress(key: .escape, modifiers: [])) == .handled)
        #expect(model.blurToken == blur + 1)
        #expect(view.handle(FakeKeyPress(key: "d", modifiers: [])) == .handled)
        #expect(sent.all.last == .dismissSuggestion(id: S.npm.id))
    }

    @Test func theLogShowsItsTailOrEverything() {
        let lines = (1...30).map { "line \($0)" } + [""]
        #expect(UpdateLogView.tail(lines, isRunning: true) == (25...30).map { "line \($0)" } + [""])
        #expect(UpdateLogView.tail([], isRunning: true) == ["Waiting for output…"])
        #expect(UpdateLogView.tail([], isRunning: false) == [])
        UpdateLogView(lines: lines, isRunning: false).toggle()
        let all = Canvas(alignment: .top) { UpdateLogView(lines: lines, isRunning: false, showsAll: true).frame(width: 420) }
        let png = renderPNG(NSHostingController(rootView: all), size: CGSize(width: 480, height: 220))
        #expect(png != nil)
    }

    @Test func theRowsHelpersSayWhatTheyShow() {
        // A detail shows four lines until its row is selected, then all of it.
        #expect(SuggestionRow.detailLineLimit(expanded: false) == 4 && SuggestionRow.detailLineLimit(expanded: true) == nil)
        #expect(SuggestionHeadLayout.isInline(width: 420) && !SuggestionHeadLayout.isInline(width: 419))
        #expect(SuggestionRow.tint(.urgent) == Palette.danger)
        #expect(SuggestionRow.tint(.soon) == Palette.warning)
        #expect(SuggestionRow.tint(.info) == Palette.textSecondary)
        #expect(SuggestionRow.tone(.succeeded) == .success)
        #expect(SuggestionRow.tone(.refused("x")) == .danger)
        #expect(SuggestionRow.tone(.lost) == .neutral)
        #expect(SuggestionRow.resultSymbol(.failed(status: 1)) == "xmark")
        #expect(SuggestionRow.resultSymbol(.refused("x")) == "nosign")
        #expect(SuggestionRow.resultSymbol(.running) == nil)
        #expect(SuggestionConfirmation.agentName(.claude) == "Claude Code")
        #expect(SuggestionConfirmation.agentName(.unknown) == "the agent")
    }

    @Test func theMenuAndButtonsActOnTheirRow() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.rg, S.npm, S.docker], more: 0, mutes: []))
        let store = model.suggestions
        let menu = SuggestionMenu(model: model, store: store, row: SuggestionRowModel(S.npm))
        menu.snoozeWeek()
        #expect(sent.all.last == .snoozeSuggestion(id: S.npm.id, days: 7))
        SuggestionMenu(model: model, store: store, row: SuggestionRowModel(S.docker)).muteSubject()
        #expect(sent.all.last == .muteSuggestions(kind: .brewCask, subject: "docker", muted: true))
        let other = makeModel()
        other.apply(.suggestions(items: [S.npm, S.codex, S.ideaItem], more: 0, mutes: []))
        SuggestionMenu(model: other, store: other.suggestions, row: SuggestionRowModel(S.ideaItem)).snoozeDay()
        #expect(sent.all.last == .snoozeSuggestion(id: S.ideaItem.id, days: 1))
        SuggestionMenu(model: other, store: other.suggestions, row: SuggestionRowModel(S.npm)).dismiss()
        #expect(sent.all.last == .dismissSuggestion(id: S.npm.id))
        SuggestionMenu(model: other, store: other.suggestions, row: SuggestionRowModel(S.codex)).muteKind()
        #expect(sent.all.last == .muteSuggestions(kind: .agentUpdate, subject: nil, muted: true))
        var tapped: [String] = []
        SuggestionRow(model: model, store: store, row: SuggestionRowModel(S.ideaItem), isSelected: false, onTap: { tapped.append($0) })
            .tap()
        #expect(tapped == [S.ideaItem.id])
        #expect(SuggestionsFeed.isSelected("a", selection: "a", focused: true))
        #expect(!SuggestionsFeed.isSelected("a", selection: "a", focused: false))
        #expect(!SuggestionsFeed.isSelected("a", selection: "b", focused: true))
        let row = SuggestionRow(model: model, store: store, row: SuggestionRowModel(S.rg), isSelected: true, onTap: { _ in })
        row.act()
        #expect(store.armed == S.rg.id)
        let confirmation = SuggestionConfirmation(model: model, store: store, row: SuggestionRowModel(S.rg))
        confirmation.cancel()
        #expect(store.armed == nil)
        row.act()
        confirmation.send()
        #expect(sent.all.last == .runSuggestedUpdate(id: S.rg.id, facts: "14.1.0->14.1.1"))
    }

    @Test func mutesAreListedAndUndoableInSettings() {
        let model = makeModel()
        let mutes = [
            SuggestionMute(kind: .brewFormula, subject: "ripgrep"), SuggestionMute(kind: .idea, subject: ProjectFixtures.path),
            SuggestionMute(kind: .npmGlobal, subject: nil), SuggestionMute(kind: .environment, subject: "bad\u{1B}[2Jname"),
        ]
        model.apply(.suggestions(items: [], more: 0, mutes: mutes))
        #expect(model.suggestions.muteRows.map(\.title) == [
            "Homebrew: ripgrep", "Ideas for mission-control (/Users/me/code/mission-control)", "All npm updates",
            "Setup: badname",
        ])
        #expect(Set(model.suggestions.muteRows.map(\.id)).count == 4)
        SuggestionMuteLine(model: model, row: model.suggestions.muteRows[1]).unmute()
        #expect(sent.all.last == .muteSuggestions(kind: .idea, subject: ProjectFixtures.path, muted: false))
        let notices = SuggestionNoticeSettings(preferences: nil)
        let card = Canvas(alignment: .top) { SuggestionSettingsCard(model: model, notices: notices).frame(width: 620) }
        assertAppearances(of: card, size: CGSize(width: 680, height: 420), named: "suggestions-settings")
        model.apply(.suggestions(items: [], more: 0, mutes: []))
        let empty = Canvas(alignment: .top) { SuggestionSettingsCard(model: model, notices: notices).frame(width: 620) }
        assertAppearances(of: empty, size: CGSize(width: 680, height: 240), named: "suggestions-settings-empty")
        let page = SupervisorSettingsPage(host: nil, key: nil, budget: nil, model: model, notices: notices)
        assertAppearances(of: Canvas(alignment: .top) { page.frame(width: 620) }, size: CGSize(width: 680, height: 520),
                          named: "suggestions-settings-laptop")
    }

    @Test func aProjectPageShowsItsProblemsAboveItsIdeas() throws {
        let model = Models.projectPage(state: ProjectSupervisorState(
            projectPath: ProjectFixtures.path, summary: nil, ideas: ProjectFixtures.ideas, thread: [], busy: false,
            suggestions: [S.env, S.ideaItem]))
        let page = try #require(model.projectPage)
        #expect(model.projectFeed?.rows.map(\.id) == [S.env.id])
        let column = Canvas(alignment: .top) { ProjectSupervisorColumn(model: model, page: page).frame(width: 520, height: 720) }
        assertAppearances(of: column, size: CGSize(width: 580, height: 780), named: "project-suggestions")
    }

    @Test func homeShowsTheFeedAndTheSidebarCountsIt() {
        let model = makeModel()
        model.apply(.suggestions(items: [S.macOS, S.rg, S.docker], more: 0, mutes: []))
        model.show(.home)
        let window = RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true))
        assertAppearances(of: window, size: SnapshotSize.window, named: "home-suggestions")
    }
}
