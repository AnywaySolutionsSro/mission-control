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
}
