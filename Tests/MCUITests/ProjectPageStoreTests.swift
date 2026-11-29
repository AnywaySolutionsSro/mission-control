import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The project page's store: reducers, sanitizing and bounds.
@MainActor
struct ProjectPageStoreTests {
    typealias F = ProjectFixtures

    func makeStore(budget: SupervisorBudget? = nil) -> ProjectPageStore {
        ProjectPageStore(projectPath: F.path, name: "mission-control", budget: budget)
    }

    @Test func startsEmptyAndNotLoaded() {
        let store = makeStore()
        #expect(!store.hasLoaded)
        #expect(store.summary == nil && store.ideas.isEmpty && store.thread.isEmpty && !store.busy)
        #expect(store.budget == nil)
        #expect(store.allowsWork)
        #expect(!store.isNotConfigured)
        #expect(store.displayPath == F.path)
    }

    @Test func theStateFillsThePageAndIdeasComeNewestFirst() throws {
        let store = makeStore()
        store.apply(F.state(busy: true))
        #expect(store.hasLoaded)
        #expect(store.busy)
        #expect(store.ideas.map(\.id) == [Fixtures.id(101), Fixtures.id(102), Fixtures.id(103)])
        #expect(store.thread.map(\.id) == F.thread.map(\.id))
        let summary = try #require(store.summary)
        #expect(summary.sha == "f9fe721")
        #expect(summary.body.hasPrefix("**Octopod**"))
        #expect(summary.body.contains("\n  - Flat layers"))
        // Links stay literal text.
        #expect(summary.body.contains("[the spec](https://example.com)"))
    }

    @Test func anotherProjectsMessagesAreIgnored() {
        let store = makeStore()
        store.apply(F.state(project: F.other))
        #expect(!store.hasLoaded)
        store.apply(F.idea(9, title: "elsewhere", project: F.other))
        store.apply(F.message(9, .supervisor, "elsewhere", project: F.other))
        store.apply(ProjectSummary(projectPath: F.other, generatedAt: Fixtures.now, headSha: nil, body: "x"))
        #expect(store.ideas.isEmpty && store.thread.isEmpty && store.summary == nil)
    }

    @Test func aStateDropsForeignEntriesAndDismissedIdeas() {
        let store = makeStore()
        let foreignSummary = ProjectSummary(projectPath: F.other, generatedAt: Fixtures.now, headSha: nil, body: "x")
        store.apply(F.state(
            summary: foreignSummary,
            ideas: [F.idea(1, title: "kept"), F.idea(2, title: "gone", status: .dismissed), F.idea(3, title: "x", project: F.other)],
            thread: [F.message(1, .user, "hi"), F.message(2, .user, "x", project: F.other)]
        ))
        #expect(store.summary == nil)
        #expect(store.ideas.map(\.title) == ["kept"])
        #expect(store.thread.map(\.body) == ["hi"])
    }

    @Test func anIdeaUpdateReplacesInsertsOrRemoves() {
        let store = makeStore()
        store.apply(F.state())
        store.apply(F.idea(3, title: "A weekly digest, revised", status: .accepted, age: 1_800))
        #expect(store.ideas.count == 3)
        #expect(store.ideas[2].title == "A weekly digest, revised")
        #expect(store.ideas[2].status == .accepted)
        store.apply(F.idea(4, title: "Brand new", age: 10))
        #expect(store.ideas.first?.title == "Brand new")
        store.apply(F.idea(1, title: "x", status: .dismissed))
        #expect(!store.ideas.contains { $0.id == Fixtures.id(101) })
    }

    @Test func equalTimesKeepAStableOrder() {
        let store = makeStore()
        store.apply(F.idea(2, title: "b", age: 5))
        store.apply(F.idea(1, title: "a", age: 5))
        #expect(store.ideas.map(\.title) == ["a", "b"])
    }

    @Test func ideasAreCapped() {
        let store = makeStore()
        store.apply(F.state(ideas: (0..<80).map { F.idea($0, title: "i\($0)", age: Double($0)) }))
        #expect(store.ideas.count == ProjectPageStore.ideaLimit)
        #expect(store.ideas.first?.title == "i0")
    }

    @Test func threadMessagesAppendDedupeAndAreCapped() {
        let store = makeStore()
        store.apply(F.state(thread: []))
        store.apply(F.message(1, .user, "one"))
        store.apply(F.message(1, .user, "one, edited"))
        #expect(store.thread.map(\.body) == ["one, edited"])
        for n in 2...(ProjectPageStore.threadLimit + 5) {
            store.apply(F.message(n, .supervisor, "m\(n)"))
        }
        #expect(store.thread.count == ProjectPageStore.threadLimit)
        #expect(store.thread.last?.body == "m\(ProjectPageStore.threadLimit + 5)")
        let long = (0..<300).map { F.message($0, .user, "s\($0)", project: F.path) }
        store.apply(F.state(thread: long))
        #expect(store.thread.count == ProjectPageStore.threadLimit)
        #expect(store.thread.first?.body == "s100")
    }

    @Test func aSummaryAndABudgetReplaceTheirs() throws {
        let store = makeStore(budget: F.budget(.active))
        #expect(store.budget?.state == .active)
        store.apply(ProjectSummary(projectPath: F.path, generatedAt: Fixtures.now, headSha: nil, body: "Fresh"))
        #expect(store.summary?.body == "Fresh")
        #expect(store.summary?.sha == nil)
        store.apply(F.budget(.stopped))
        #expect(store.budget?.state == .stopped)
        #expect(!store.allowsWork)
        store.apply(F.budget(.notConfigured))
        #expect(store.isNotConfigured)
    }

    @Test func discussingAnIdeaAnchorsTheNextMessage() throws {
        let store = makeStore()
        store.apply(F.state())
        #expect(store.takeMessage() == nil)
        store.discuss(Fixtures.id(101))
        #expect(store.composerFocusToken == 1)
        #expect(store.discussingIdea?.id == Fixtures.id(101))
        store.draft = "  Is this worth it?\n "
        let message = try #require(store.takeMessage())
        #expect(message.text == "Is this worth it?")
        #expect(message.ideaId == Fixtures.id(101))
        #expect(store.draft.isEmpty)
        #expect(store.discussingIdeaId == nil)

        store.discuss(Fixtures.id(102))
        store.stopDiscussing()
        #expect(store.discussingIdea == nil)
        store.focusComposer()
        #expect(store.composerFocusToken == 3)
    }

    @Test func removingAnIdeaEndsItsDiscussion() {
        let store = makeStore()
        store.apply(F.state())
        store.discuss(Fixtures.id(102))
        store.removeIdea(Fixtures.id(101))
        #expect(store.discussingIdeaId == Fixtures.id(102))
        store.removeIdea(Fixtures.id(102))
        #expect(store.discussingIdeaId == nil)
        #expect(store.ideas.map(\.id) == [Fixtures.id(103)])
    }

    @Test func anIdeaGoneFromThePageIsNotSentAsTheAnchor() throws {
        let store = makeStore()
        store.apply(F.state())
        store.discuss(Fixtures.id(999))
        store.draft = "still send it"
        let message = try #require(store.takeMessage())
        #expect(message.ideaId == nil)
    }
}

/// Sanitizing and display models for supervisor text.
struct SupervisorTextTests {
    @Test func multilineKeepsLinesAndIndentationAndDropsHiddenScalars() {
        let text = SupervisorText.multiline("\n\n# Title\u{1B}[31m red\u{202E}\n\n\n\n\t- item\n      deep\n \n", maxLength: 500)
        #expect(text == "# Title red\n\n    - item\n      deep")
    }

    @Test func indentationIsCapped() {
        #expect(SupervisorText.indentation(of: Substring(String(repeating: " ", count: 40) + "x")).count == SupervisorText.Limits.indent)
        #expect(SupervisorText.indentation(of: "x  ") == "")
    }

    @Test func multilineIsBoundedByLengthLinesAndScan() {
        let long = SupervisorText.multiline(String(repeating: "word ", count: 2_000), maxLength: 100)
        #expect(long.count <= 100)
        #expect(long.hasSuffix("…"))

        let manyLines = SupervisorText.multiline(String(repeating: "a\n", count: 1_000), maxLength: 100_000)
        #expect(manyLines.split(separator: "\n").count == SupervisorText.Limits.lines)
        #expect(manyLines.hasSuffix("…"))

        let twoLines = SupervisorText.multiline("abcdef\nghijkl", maxLength: 7)
        #expect(twoLines == "abcdef…")
        // A later line far longer than what is left is read only as far as it can show.
        let tail = SupervisorText.multiline("abcdef\n" + String(repeating: "g", count: 40), maxLength: 10)
        #expect(tail.hasPrefix("abcdef\ng") && tail.hasSuffix("…") && tail.count <= 10)

        // Only a bounded prefix of a huge payload is read.
        let huge = SupervisorText.multiline(String(repeating: "\u{200B}", count: 50_000) + "tail", maxLength: 10)
        #expect(huge == "…")
    }

    @Test func dollarsAreWholeAndSafe() {
        #expect(SupervisorText.dollars(161.6) == "$162")
        #expect(SupervisorText.dollars(-4) == "$0")
        #expect(SupervisorText.dollars(.nan) == "$0")
        #expect(SupervisorText.dollars(.infinity) == "$0")
        #expect(SupervisorText.dollars(5e12) == "$1000000")
    }

    @Test func shortShaIsSanitized() {
        #expect(SupervisorText.shortSha("f9fe7214c0ffee") == "f9fe721")
        #expect(SupervisorText.shortSha("\u{1B}[1mab") == "ab")
    }

    @Test func theBudgetPillReadsTheState() {
        let active = BudgetPillModel(ProjectFixtures.budget(.active))
        #expect(active.label == "Active" && active.tone == .success && active.allowsWork)
        #expect(active.reason == "$12 of $200 this month")
        let limited = BudgetPillModel(ProjectFixtures.budget(.limited, spent: 162, reason: "Past 80 %\u{1B}[2J"))
        #expect(limited.label == "Limited · $162 of $200" && limited.tone == .warning && limited.allowsWork)
        #expect(limited.reason == "Past 80 %")
        let stopped = BudgetPillModel(ProjectFixtures.budget(.stopped, reason: ""))
        #expect(stopped.label == "Stopped" && stopped.tone == .danger && !stopped.allowsWork)
        #expect(stopped.reason == "$12 of $200 this month")
        let none = BudgetPillModel(ProjectFixtures.budget(.notConfigured))
        #expect(none.label == "Not configured" && !none.allowsWork)
    }

    @Test func ideaCardsAreSanitizedAndBounded() {
        let idea = ProjectFixtures.idea(
            1, title: "\u{1B}]0;pwn\u{07}Title " + String(repeating: "t", count: 300),
            rationale: String(repeating: "r ", count: 2_000), prompt: "  \n "
        )
        let card = IdeaCardModel(idea)
        #expect(card.title.hasPrefix("Title "))
        #expect(card.title.count == SupervisorText.Limits.title)
        #expect(card.rationale.count <= SupervisorText.Limits.rationale)
        #expect(IdeaCardModel(ProjectFixtures.idea(3, title: "t")).startPrompt == "Do the thing carefully")
    }

    @Test func kindsHaveLabelsAndSymbols() {
        let kinds: [SupervisorIdea.Kind] = [.idea, .recommendation, .opinion, .question]
        #expect(kinds.map(\.label) == ["Idea", "Recommendation", "Opinion", "Question"])
        #expect(Set(kinds.map(\.symbol)).count == 4)
    }

    @Test func anEmptyShaIsNoSha() {
        let summary = SummaryCardModel(ProjectSummary(projectPath: "/p", generatedAt: Fixtures.now, headSha: "\u{200B}", body: "b"))
        #expect(summary.sha == nil)
    }
}
