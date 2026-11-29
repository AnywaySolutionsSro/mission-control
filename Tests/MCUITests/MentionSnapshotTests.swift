import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The `@` picker, dark and light: files then agents, a hostile name drawn inert, the search
/// still running, nothing found, and the picker over the composer.
@MainActor
struct MentionSnapshotTests {
    static let size = CGSize(width: 560, height: 340)

    static let files = [
        FileMatch(path: "Sources/MCHost/", isDirectory: true),
        FileMatch(path: "Sources/MCHost/Engine/HostEngine.swift", isDirectory: false),
        FileMatch(path: "Tests/MCHostTests/HostEngineTests.swift", isDirectory: false),
    ]

    func picker(_ query: String, files: [FileMatch]? = files, moves: Int = 0) -> MentionPicker {
        let typed = MentionPickerTests.picker().typing(query, newId: MentionPickerTests.first).0
        let answered = files.map { typed.receiving(requestId: MentionPickerTests.first, items: $0, catalog: nil) } ?? typed
        return (0..<moves).reduce(answered) { picked, _ in picked.moving(by: 1) }
    }

    func canvas(_ picker: MentionPicker, searching: Bool = false) -> some View {
        Canvas(alignment: .top) { MentionPickerView(picker: picker, isSearching: searching, onAccept: { _ in }) }
    }

    @Test func filesThenAgents() {
        assertAppearances(of: canvas(picker("host", moves: 1)), size: Self.size, named: "mention-files-agents")
    }

    /// An RTL override and a bell in a file name are shown as tokens, and the row says why
    /// it can't be picked.
    @Test func hiddenCharactersShowAsTokens() {
        let hostile = [FileMatch(path: "invoice\u{202E}fdp.exe", isDirectory: false), FileMatch(path: "bell\u{07}.txt", isDirectory: false)]
        let view = canvas(picker("", files: hostile + Self.files))
        assertAppearances(of: view, size: CGSize(width: 560, height: 400), named: "mention-hidden-characters")
    }

    @Test func searchingAndNothingFound() {
        assertAppearances(of: canvas(picker("plan", files: nil), searching: true), size: CGSize(width: 560, height: 160), named: "mention-searching")
        assertAppearances(of: canvas(picker("zzz", files: [])), size: CGSize(width: 560, height: 120), named: "mention-empty")
    }

    /// VoiceOver hears the list open, each new highlight and a new note; a note that goes says nothing.
    @Test func voiceOverHearsTheListTheHighlightAndTheNote() {
        var heard: [String] = []
        func view(_ picker: MentionPicker, searching: Bool) -> MentionPickerView {
            MentionPickerView(picker: picker, isSearching: searching, onAccept: { _ in }, announce: { heard.append($0) })
        }
        let first = picker("host")
        let host = NSHostingView(rootView: view(first, searching: false))
        host.frame = CGRect(origin: .zero, size: Self.size)
        host.layoutSubtreeIfNeeded()
        #expect(heard == [MentionPickerView.openedAnnouncement(rows: first.rows.count)])
        let moved = first.moving(by: 1)
        host.rootView = view(moved, searching: false)
        host.layoutSubtreeIfNeeded()
        #expect(heard.last == MentionRowView.spoken(moved.rows[1]))
        host.rootView = view(moved, searching: true)
        host.layoutSubtreeIfNeeded()
        #expect(heard.last == "Searching files…")
        let count = heard.count
        host.rootView = view(moved, searching: false)
        host.layoutSubtreeIfNeeded()
        #expect(heard.count == count)
    }

    /// A row accepted through the model's actions takes that row.
    @Test func theModelsActionsAcceptTheRow() {
        let model = MentionModelTests().makeModel(features: [.ping])
        MentionModelTests().type("@pla", in: model)
        let actions = MentionActions(model: model, sessionId: MentionModelTests.id)
        #expect(actions.picker?.rows.map(\.name) == ["planner"])
        actions.accept(0)
        #expect(model.mentionPicker == nil)
        #expect(model.composerMentions[MentionModelTests.id]?.map(\.name) == ["planner"])
    }

    /// The list grows upward from the composer's top edge.
    @Test func overTheComposer() {
        let actions = MentionActions(picker: picker("host"), caretMoved: { _, _ in }, key: { _ in false }, accept: { _ in })
        let view = Canvas(alignment: .bottom) {
            Composer(
                text: .constant("look at @host"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
                mentions: actions, onSend: {})
        }
        assertAppearances(of: view, size: CGSize(width: 640, height: 420), named: "composer-mention-picker")
    }

    /// Twenty rows, the 16th highlighted: the list shows the eight ending at it.
    @Test func aLongListScrollsToTheHighlight() {
        let files = (1...20).map { FileMatch(path: "Sources/MCHost/Engine/Part\($0).swift", isDirectory: false) }
        let actions = MentionActions(
            picker: picker("part", files: files, moves: 15), caretMoved: { _, _ in }, key: { _ in false }, accept: { _ in })
        let view = Canvas(alignment: .bottom) {
            Composer(
                text: .constant("look at @part"), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
                mentions: actions, onSend: {})
        }
        assertAppearances(of: view, size: CGSize(width: 640, height: 700), named: "composer-mention-long")
    }

    /// Accepted mentions are tinted in the text.
    @Test func chipsInTheComposer() {
        let mentions = [
            Mention(kind: .agent, name: "planner", path: nil),
            Mention(kind: .file, name: "MCHost", path: "Sources/MCHost/"),
        ]
        let actions = MentionActions(picker: nil, mentions: mentions, caretMoved: { _, _ in }, key: { _ in false }, accept: { _ in })
        let view = Canvas(alignment: .bottom) {
            Composer(
                text: .constant("ask @planner to read @Sources/MCHost/, then stop"), isFocused: .constant(true),
                agent: .claude, permissionMode: .rules, mentions: actions, onSend: {})
        }
        assertAppearances(of: view, size: CGSize(width: 640, height: 200), named: "composer-mention-chips")
    }

    /// The window holds the highlight: the first eight rows, then the eight ending at it.
    @Test func theWindowFollowsTheHighlight() {
        #expect(MentionPickerView.window(count: 3, selection: 2) == 0..<3)
        #expect(MentionPickerView.window(count: 20, selection: 0) == 0..<8)
        #expect(MentionPickerView.window(count: 20, selection: 7) == 0..<8)
        #expect(MentionPickerView.window(count: 20, selection: 15) == 8..<16)
        #expect(MentionPickerView.window(count: 20, selection: 19) == 12..<20)
        #expect(MentionPickerView.window(count: 0, selection: 0) == 0..<0)
        #expect(MentionPickerView.window(count: 20, selection: 99) == 12..<20)
        #expect(MentionPickerView.position(of: 8..<16, count: 20) == "9–16 of 20")
        #expect(MentionPickerView.position(of: 0..<3, count: 3) == nil)
    }

    @Test func announcementsAndHighlight() {
        #expect(MentionPickerView.openedAnnouncement(rows: 1) == "1 mention")
        #expect(MentionPickerView.openedAnnouncement(rows: 3) == "3 mentions")
        let view = MentionPickerView(picker: picker("host", moves: 1), onAccept: { _ in })
        #expect(view.highlighted == "@Sources/MCHost/Engine/HostEngine.swift, File")
        #expect(MentionPickerView(picker: picker("zzz", files: []), onAccept: { _ in }).highlighted == nil)
    }
}
