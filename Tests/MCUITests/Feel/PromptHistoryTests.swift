import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// ↑ / ↓ on the composer's first / last line walk this session's prompts, as in the TUIs
/// (spec §8a.3); the unsent draft waits at the bottom.
struct PromptHistoryTests {
    func user(_ id: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: Fixtures.now, kind: .userMessage(text: text))
    }

    @Test func upRecallsAndDownReturnsToTheDraft() throws {
        let history = PromptHistory().recording("one").recording("two")
        let (h1, t1) = try #require(history.previous(draft: "unsent"))
        #expect(t1 == "two")
        let (h2, t2) = try #require(h1.previous(draft: "two"))
        #expect(t2 == "one")
        #expect(h2.previous(draft: "one") == nil)
        let (h3, t3) = try #require(h2.next())
        #expect(t3 == "two")
        let (h4, t4) = try #require(h3.next())
        #expect(t4 == "unsent")
        // Back at the draft: nothing further down.
        #expect(h4.next() == nil)
        #expect(!h4.isRecalling)
    }

    @Test func anEmptyHistoryRecallsNothing() {
        #expect(PromptHistory().previous(draft: "x") == nil)
        #expect(PromptHistory().next() == nil)
    }

    @Test func consecutiveDuplicatesCollapseAndBlanksAreNotKept() {
        let history = PromptHistory().recording("same").recording("same").recording("other").recording("same")
            .recording("   \n")
        #expect(history.entries == ["same", "other", "same"])
    }

    @Test func recordingEndsARecall() throws {
        let (walking, _) = try #require(PromptHistory().recording("one").previous(draft: ""))
        #expect(walking.isRecalling)
        let recorded = walking.recording("two")
        #expect(!recorded.isRecalling)
        #expect(recorded.previous(draft: "")?.text == "two")
    }

    @Test func theHistoryIsBounded() {
        let history = (0...PromptHistory.limit).reduce(PromptHistory()) { $0.recording("p\($1)") }
        #expect(history.entries.count == PromptHistory.limit)
        #expect(history.entries.first == "p1")
        #expect(history.entries.last == "p\(PromptHistory.limit)")
    }

    @Test func seedingTakesTheConversationsUserMessagesOnce() {
        let items = [
            user("u1", "first"),
            TimelineItem(id: "a1", at: Fixtures.now, kind: .assistantText(text: "ignored")),
            user("u2", "second"),
            user("u3", "second"),
        ]
        let seeded = PromptHistory().recording("typed here").seeded(from: items)
        // Older than what was typed in this app, consecutive duplicates collapsed.
        #expect(seeded.entries == ["first", "second", "typed here"])
        #expect(seeded.seeded(from: [user("u4", "again")]) == seeded)
    }

    @Test func seededTextIsWhatTheConversationShows() {
        let hostile = "run \u{1B}[31mthis\u{1B}[0m\u{202E}\nsecond line"
        let seeded = PromptHistory().seeded(from: [user("u1", hostile), user("u2", " \n")])
        #expect(seeded.entries == ["run this\nsecond line"])
    }

    @Test func seedingReadsOnlyTheNewestMessages() {
        let items = (0..<(PromptHistory.limit * 3)).map { user("u\($0)", "m\($0)") }
        let seeded = PromptHistory().seeded(from: items)
        #expect(seeded.entries.count == PromptHistory.limit)
        #expect(seeded.entries.last == "m\(PromptHistory.limit * 3 - 1)")
    }
}

extension PromptHistoryTests {
    /// Seeding ends a recall; the parked draft stays for ↓ or the next send.
    @Test func seedingEndsARecallAndKeepsTheParkedDraft() throws {
        let (walking, text) = try #require(PromptHistory().recording("mine").previous(draft: "draft"))
        #expect(text == "mine")
        let seeded = walking.seeded(from: [user("u1", "older")])
        #expect(!seeded.isRecalling)
        #expect(seeded.parked == "draft")
        #expect(seeded.entries == ["older", "mine"])
    }

    /// A prompt recorded here that the conversation also shows is kept once, where the
    /// conversation has it.
    @Test func seedAndRecordOverlapsAreKeptOnce() {
        let history = PromptHistory().recording("two").recording("four")
            .seeded(from: [user("u1", "one"), user("u2", "two"), user("u3", "three")])
        #expect(history.entries == ["one", "two", "three", "four"])
    }

    @Test func aLongPromptIsKeptCutAndMarked() throws {
        let long = String(repeating: "a", count: PromptHistory.entryLimit + 5)
        let recorded = try #require(PromptHistory().recording(long).entries.first)
        #expect(recorded.unicodeScalars.count == PromptHistory.entryLimit)
        #expect(recorded.hasSuffix("…"))
        let seeded = try #require(PromptHistory().seeded(from: [user("u1", long)]).entries.first)
        #expect(seeded.hasSuffix("…"))
        #expect(seeded.unicodeScalars.count <= PromptHistory.entryLimit)
        // Exactly at the limit, and many bytes but few scalars: kept whole.
        let exact = String(repeating: "b", count: PromptHistory.entryLimit)
        #expect(PromptHistory.cut(exact) == exact)
        let wide = String(repeating: "😀", count: PromptHistory.entryLimit / 2)
        #expect(PromptHistory.cut(wide) == wide)
    }

    @Test func editingTheRecalledPromptEndsTheRecall() throws {
        let (walking, text) = try #require(PromptHistory().recording("one").recording("two").previous(draft: "draft"))
        #expect(walking.recalledText == text)
        #expect(walking.editing(text) == walking)
        let edited = walking.editing("two, edited")
        #expect(!edited.isRecalling)
        #expect(edited.recalledText == nil)
        #expect(edited.parked == "draft")
        // ↑ from the edit starts at the newest again, and parks the edit: it is not lost.
        let (again, newest) = try #require(edited.previous(draft: "two, edited"))
        #expect(newest == "two")
        #expect(again.parked == "two, edited")
        let (_, back) = try #require(again.next())
        #expect(back == "two, edited")
        #expect(PromptHistory().editing("x") == PromptHistory())
    }
}
