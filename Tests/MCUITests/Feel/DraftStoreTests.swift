import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Each session keeps its unsent text, caret, selection and mentions (spec §8a.4 rule 3).
struct DraftStoreTests {
    static let empty = Draft(text: "", selection: 0..<0, mentions: [])
    static let file = Mention(kind: .file, name: "README.md", path: "README.md")

    @Test func aDraftIsKeptPerSession() {
        let draft = Draft(text: "half a thought", selection: 5..<9, mentions: [Self.file])
        let store = DraftStore().setting(draft, for: "a")
        #expect(store.draft(for: "a") == draft)
        #expect(store.draft(for: "b") == Self.empty)
    }

    @Test func draftsOfRemovedSessionsAreDropped() {
        let store = DraftStore()
            .setting(Draft(text: "keep", selection: 4..<4, mentions: []), for: "a")
            .setting(Draft(text: "gone", selection: 0..<0, mentions: []), for: "b")
        #expect(store.keeping { $0 == "a" }.draft(for: "b") == Self.empty)
        #expect(store.keeping { $0 == "a" }.draft(for: "a").text == "keep")
    }

    @Test func anEmptyDraftIsNotKept() {
        let store = DraftStore().setting(Draft(text: "x", selection: 1..<1, mentions: []), for: "a").setting(Self.empty, for: "a")
        #expect(store == DraftStore())
    }

    @Test func theSelectionStaysInsideTheText() {
        // UTF-16: "é" is one unit, the emoji two.
        let text = "é😀"
        #expect(Draft(text: text, selection: 1..<99, mentions: []).selection == 1..<3)
        #expect(Draft(text: text, selection: -5..<(-1), mentions: []).selection == 0..<0)
        #expect(Draft(text: "", selection: Int.min..<Int.max, mentions: []).selection == 0..<0)
        #expect(Draft(text: text, selection: Int.max..<Int.max, mentions: []).selection == 3..<3)
    }

    @Test func mentionsAreBounded() {
        let many = (0..<(DraftMentions.limit + 10)).map { Mention(kind: .file, name: "f\($0)", path: "f\($0)") }
        #expect(Draft(text: "x", selection: 0..<0, mentions: many).mentions.count == DraftMentions.limit)
    }

    @Test func textAndMentionsChangeWithoutLosingTheRest() {
        let store = DraftStore().setting(Draft(text: "hello there", selection: 6..<11, mentions: [Self.file]), for: "a")
        let shorter = store.settingText("hello", for: "a")
        #expect(shorter.draft(for: "a") == Draft(text: "hello", selection: 5..<5, mentions: [Self.file]))
        let noMentions = store.settingMentions([], for: "a")
        #expect(noMentions.draft(for: "a").selection == 6..<11)
        #expect(noMentions.draft(for: "a").mentions.isEmpty)
        #expect(store.settingSelection(0..<5, for: "a").draft(for: "a").selection == 0..<5)
        // Unchanged values give back the same store.
        #expect(store.settingText("hello there", for: "a") == store)
    }

    @Test func theTextsAndMentionsAreListedBySession() {
        let store = DraftStore()
            .setting(Draft(text: "a text", selection: 0..<0, mentions: []), for: "a")
            .setting(Draft(text: "", selection: 0..<0, mentions: [Self.file]), for: "b")
        #expect(store.texts == ["a": "a text"])
        #expect(store.mentionLists == ["b": [Self.file]])
    }
}
