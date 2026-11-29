import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W4-QUIET: runs of tool calls fold to one quiet line ("Working · 4 steps", "4 steps ·
/// 1 failed · +12 −4 in 1 file") that opens to the capsules; per strip, per session.
@MainActor
struct ToolStepsTests {
    let sent = SentMessages()

    static func call(
        _ id: String, _ status: ToolCall.Status, name: String = "Bash", path: String? = nil,
        added: Int? = nil, removed: Int? = nil
    ) -> ToolCallRow {
        ToolCallRow(ToolCall(
            toolUseId: id, name: name, summary: "\(id) summary", status: status,
            filePath: path, linesAdded: added, linesRemoved: removed))
    }

    /// The tool-heavy strip: read, grep, edit, failed test, MCP, running lint.
    static var heavyCalls: [ToolCallRow] {
        guard case .tools(_, let calls) = TimelineFixtures.rows(TimelineFixtures.toolHeavy)[2] else { return [] }
        return calls
    }

    static let doneCalls = [
        call("a", .succeeded, name: "Read", path: "README.md"),
        call("b", .succeeded),
        call("c", .succeeded),
    ]

    /// Sessions area, `s-9b10` open with the tool-heavy conversation.
    func makeModel(items: [TimelineItem] = TimelineFixtures.toolHeavy) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: items, reset: true))
        // The session opens with its composer focused; these tests drive the conversation.
        model.isComposerFocused = false
        return model
    }

    func press(_ model: AppModel, _ key: Character) -> Bool {
        model.handle(KeyInput(key: key, modifiers: []))
    }

    // MARK: Summary

    @Test func aRunningStripSaysItIsWorking() {
        let summary = ToolStepsSummary([Self.call("a", .succeeded), Self.call("b", .running)])
        #expect(summary.isRunning)
        #expect(summary.text == "Working · 2 steps")
        #expect(summary.failure == nil)
        #expect(summary.editText == nil)
    }

    @Test func aFinishedStripIsJustItsCount() {
        #expect(ToolStepsSummary(Self.doneCalls).text == "3 steps")
        #expect(ToolStepsSummary([Self.call("a", .succeeded)]).text == "1 step")
        #expect(!ToolStepsSummary(Self.doneCalls).isRunning)
    }

    @Test func failuresAndEditsFollowTheCount() {
        let summary = ToolStepsSummary(Self.heavyCalls)
        #expect(summary.head == "Working · 6 steps")
        #expect(summary.failure == "1 failed")
        #expect(summary.editText == "+12 −4 in 1 file")
        #expect(summary.text == "Working · 6 steps · 1 failed · +12 −4 in 1 file")
    }

    @Test func editsAddUpOverTheirFiles() {
        let summary = ToolStepsSummary([
            Self.call("a", .succeeded, name: "Edit", path: "a.swift", added: 3, removed: 1),
            Self.call("b", .succeeded, name: "Edit", path: "a.swift", added: 2),
            Self.call("c", .failed, name: "Write", added: nil, removed: 4),
        ])
        #expect(summary.edits == ToolStepsSummary.Edits(added: 5, removed: 5, files: 2))
        #expect(summary.text == "3 steps · 1 failed · +5 −5 in 2 files")
    }

    // MARK: Expansion

    @Test func theDefaultHoldsUntilAStripIsToggled() {
        let collapsed = StripExpansion.collapsed
        #expect(!collapsed.isExpanded("t-1"))
        let opened = collapsed.toggling("t-1")
        #expect(opened.isExpanded("t-1"))
        #expect(!opened.isExpanded("t-9"))
        #expect(!opened.toggling("t-1").isExpanded("t-1"))
        #expect(StripExpansion.expanded.isExpanded("t-1"))
        #expect(!StripExpansion.expanded.toggling("t-1").isExpanded("t-1"))
    }

    @Test func theStoreKeepsItsTogglesAcrossAReset() {
        let store = TimelineStore(sessionId: "s")
        store.replaceAll(TimelineFixtures.toolHeavy)
        store.toggleStrip("t-1", expandsByDefault: false)
        #expect(store.stripOverrides == ["t-1": true])
        store.replaceAll(TimelineFixtures.toolHeavy)
        #expect(store.expansion(expandsByDefault: false).isExpanded("t-1"))
        store.toggleStrip("t-1", expandsByDefault: false)
        #expect(!store.expansion(expandsByDefault: false).isExpanded("t-1"))
    }

    @Test func eachSessionRemembersItsOwnStrips() {
        let model = makeModel()
        model.select(session: "s-e5d2")
        model.apply(.timeline(sessionId: "s-e5d2", items: TimelineFixtures.toolHeavy, reset: true))
        model.select(session: "s-9b10")
        model.toggleToolStrip("t-1", in: "s-9b10")
        let shown = try? #require(model.timelines["s-9b10"])
        let other = try? #require(model.timelines["s-e5d2"])
        #expect(shown.map { model.stripExpansion(for: $0).isExpanded("t-1") } == true)
        #expect(other.map { model.stripExpansion(for: $0).isExpanded("t-1") } == false)
        model.toggleToolStrip("t-1", in: "gone")
    }

    @Test func theSettingChangesTheDefaultNotTheToggles() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        model.toggleToolStrip("t-1", in: "s-9b10")
        model.toolSteps = .expanded
        #expect(model.stripExpansion(for: store).expandsByDefault)
        #expect(model.stripExpansion(for: store).isExpanded("t-1"))
        model.toggleToolStrip("t-1", in: "s-9b10")
        #expect(!model.stripExpansion(for: store).isExpanded("t-1"))
    }

    // MARK: Keyboard

    @Test func theCursorStopsOnStripsAndReturnTogglesThem() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        #expect(model.turnIds == ["u-1", "a-1", "t-1", "a-2"])
        #expect(press(model, "k"))
        #expect(press(model, "k"))
        #expect(model.activeTurnCursor == "t-1")
        #expect(model.handle(KeyInput(key: KeyEquivalent.return.character, modifiers: [])))
        #expect(model.stripExpansion(for: store).isExpanded("t-1"))
        #expect(press(model, "o"))
        #expect(!model.stripExpansion(for: store).isExpanded("t-1"))
        #expect(model.turnCursorId == "t-1")
    }

    @Test func returnOnAMessageTogglesNothing() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        #expect(press(model, "k"))
        #expect(press(model, "o"))
        #expect(store.stripOverrides.isEmpty)
        #expect(!model.toggleStripAtCursor())
    }

    @Test func aQuestionIsNoStop() {
        let model = makeModel(items: [
            TimelineFixtures.user("u-1", 0, "Fix it"),
            TimelineFixtures.tool("q-1", 1, ToolCall(
                toolUseId: "q", name: "AskUserQuestion", summary: "q", status: .running,
                question: QuestionUIFixtures.restore)),
        ])
        #expect(model.turnIds == ["u-1"])
    }

    // MARK: Settings

    @Test func theChoiceIsStoredAndHandedOn() {
        let scratch = ScratchDefaults()
        let preferences = AppPreferences(defaults: scratch.defaults)
        #expect(preferences.toolSteps == .collapsed)
        scratch.defaults.set("sideways", forKey: AppPreferences.toolStepsKey)
        #expect(preferences.toolSteps == .collapsed)
        let settings = AppSettings(
            preferences: preferences, updater: nil, applyAppearance: { _ in }, fontFamilies: { [] })
        settings.toolSteps = .expanded
        #expect(preferences.toolSteps == .expanded)
        var handed: [ToolStepsChoice] = []
        settings.onToolStepsChange = { handed.append($0) }
        settings.toolSteps = .collapsed
        #expect(handed == [.collapsed])
        #expect(ToolStepsChoice.allCases.map(\.title) == ["Collapsed", "Expanded"])
        #expect(ToolStepsChoice.allCases.map(\.id) == ["collapsed", "expanded"])
        #expect(Set(ToolStepsChoice.allCases.map(\.symbol)).count == 2)
    }

    @Test func theShellKeepsTheModelInStep() throws {
        let rig = try ShellRig()
        AppPreferences(defaults: rig.scratch.defaults).toolSteps = .expanded
        let shell = AppShell(environment: rig.environment())
        #expect(shell.model.toolSteps == .expanded)
        shell.settings.toolSteps = .collapsed
        #expect(shell.model.toolSteps == .collapsed)
    }

    // MARK: Views

    @Test func aClickOnTheLineAsksForItsStrip() throws {
        var toggled: [String] = []
        let row = TimelineFixtures.rows(TimelineFixtures.toolHeavy)[2]
        TimelineRowView(row: row, onToggleStrip: { toggled.append($0) }).toggle()
        TimelineRowView(row: row).toggle()
        #expect(toggled == ["t-1"])
        let model = makeModel()
        let session = try #require(model.selectedSession)
        ConversationBody(model: model, session: session, store: model.selectedTimeline).toggleStrip("t-1")
        #expect(model.timelines["s-9b10"]?.stripOverrides == ["t-1": true])
    }

    static let lineSize = CGSize(width: 560, height: 72)

    func line(_ calls: [ToolCallRow], expansion: StripExpansion = .collapsed) -> some View {
        Canvas(alignment: .topLeading) {
            TimelineRowView(row: .tools(id: "t-1", calls: calls), expansion: expansion)
        }
    }

    @Test func collapsedWhileRunning() {
        let calls = [Self.call("a", .succeeded), Self.call("b", .running)]
        assertAppearances(of: line(calls), size: Self.lineSize, named: "tool-steps-running")
    }

    @Test func collapsedWhenDone() {
        let calls = Self.doneCalls + [Self.call("e", .succeeded, name: "Edit", path: "Hero.vue", added: 12, removed: 4)]
        assertAppearances(of: line(calls), size: Self.lineSize, named: "tool-steps-done")
    }

    @Test func collapsedWithAFailure() {
        let calls = Self.doneCalls + [Self.call("d", .failed)]
        assertAppearances(of: line(calls), size: Self.lineSize, named: "tool-steps-failed")
    }

    @Test func openedWithTheFailureRinged() {
        assertAppearances(
            of: line(Self.heavyCalls, expansion: StripExpansion.collapsed.toggling("t-1")),
            size: CGSize(width: 640, height: 160), named: "tool-steps-expanded")
    }
}
