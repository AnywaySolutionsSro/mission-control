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
    /// Seeding while a prompt is recalled keeps that prompt recalled.
    @Test func seedingDuringARecallKeepsThePlace() throws {
        let (walking, text) = try #require(PromptHistory().recording("mine").previous(draft: "draft"))
        #expect(text == "mine")
        let seeded = walking.seeded(from: [user("u1", "older")])
        #expect(seeded.isRecalling)
        #expect(seeded.previous(draft: "")?.text == "older")
        #expect(seeded.next()?.text == "draft")
    }
}
