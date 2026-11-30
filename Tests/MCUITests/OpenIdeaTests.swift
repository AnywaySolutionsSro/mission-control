import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// BUG1: "Open Idea" on an idea's row opens its project page with that idea shown and the
/// keyboard on it, whether the page was open, closed or still loading, and says so when the
/// idea is gone or the ideas never came.
@MainActor
struct OpenIdeaTests {
    typealias S = SuggestionFixtures
    typealias F = ProjectFixtures

    final class Clock: @unchecked Sendable {
        var now = Fixtures.now
    }

    /// An idea of the project page's fixtures, as the feed lists it.
    static let ideaId = Fixtures.id(103)
    static let row = S.item(
        .idea, ideaId.uuidString, title: "A weekly digest of decided requests", facts: ideaId.uuidString,
        action: .openIdea(ideaId), project: F.path)
    static let goneId = Fixtures.id(190)
    static let goneRow = S.item(
        .idea, goneId.uuidString, title: "Gone", facts: goneId.uuidString, action: .openIdea(goneId), project: F.path)

    /// The typical window on a clock the test moves.
    func makeModel(_ clock: Clock = Clock()) -> AppModel {
        _ = CardLayoutStore.measureForTests()
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.apply(.projects(Fixtures.projects))
        model.apply(.supervisorBudget(F.budget(.active)))
        model.apply(.suggestions(items: [Self.row, Self.goneRow, S.rg], more: 0, mutes: []))
        return model
    }

    /// The row's own button, as a click runs it.
    func click(_ item: Suggestion, in model: AppModel) {
        SuggestionRow(
            model: model, store: model.suggestions, row: SuggestionRowModel(item), isSelected: false,
            onTap: { model.suggestions.select($0) }
        ).act()
    }

    // MARK: The model

    /// The request for the idea's card, at that token.
    static func request(_ token: Int) -> KeyboardRequest {
        KeyboardRequest(ideaId: ideaId, token: token)
    }

    @Test func aClosedPageOpensAndShowsTheIdeaWhenItsIdeasArrive() throws {
        let model = makeModel()
        click(Self.row, in: model)
        #expect(model.selection.projectPath == F.path)
        let page = try #require(model.projectPage)
        #expect(page.revealedIdeaId == nil && page.keyboardRequest == nil, "nothing to show before the ideas")
        model.apply(.projectState(F.state()))
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardRequest == Self.request(1))
        #expect(page.revealToken == 1)
        #expect(model.toast == nil)
    }

    @Test func theRequestIsUsedOnceAndARepeatAsksAgain() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        #expect(model.projectPage === page, "the open page is kept")
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardRequest == Self.request(1))
        // The card acts on it: used up, focus held or not. An old token clears nothing.
        let idea = try #require(page.idea(Self.ideaId))
        let card = IdeaCard(model: model, idea: idea, isDiscussing: false)
        #expect(card.keyboardToken == 1)
        #expect(IdeaCard(model: model, idea: page.ideas[0], isDiscussing: false).keyboardToken == nil)
        card.keyboardRequested(0)
        #expect(page.keyboardRequest == Self.request(1))
        card.keyboardRequested(1)
        #expect(page.keyboardRequest == nil)
        #expect(card.keyboardToken == nil, "a card drawn again later takes nothing")
        // Open Idea again on the same idea: a new request.
        click(Self.row, in: model)
        #expect(page.keyboardRequest == Self.request(2))
        #expect(card.keyboardToken == 2)
    }

    @Test func aLateIdeaLeavesTheKeyboardWhereTheUserPutIt() throws {
        let model = makeModel()
        model.textFieldHasKeyboard = { false }
        model.openProject(F.path)
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        model.setEditing(.threadMessage, true)
        model.apply(.projectState(F.state()))
        #expect(page.revealedIdeaId == Self.ideaId, "still shown and scrolled to")
        #expect(page.revealToken == 1)
        #expect(page.keyboardRequest == nil, "the composer keeps the keyboard")
        // Each other holder counts too; with none, the late idea takes it.
        let cases: [(AppModel) -> Void] = [
            { $0.textFieldHasKeyboard = { true } },
            { $0.board.hasKeyboard = true },
            { model in
                let feed = SuggestionsStore(projectPath: F.path)
                feed.keyboardChanged(true)
                model.suggestions.project = feed
            },
            { $0.projectPage?.ideaKeyboardChanged(F.ideas[0].id, has: true) },
            { _ in },
        ]
        for (index, take) in cases.enumerated() {
            let other = makeModel()
            other.textFieldHasKeyboard = { false }
            other.openProject(F.path)
            click(Self.row, in: other)
            take(other)
            other.apply(.projectState(F.state()))
            let free = index == cases.count - 1
            #expect((other.projectPage?.keyboardRequest != nil) == free, "case \(index)")
            #expect(other.projectPage?.revealedIdeaId == Self.ideaId)
        }
    }

    @Test func aPageStillLoadingShowsTheIdeaWhenAnUpdateBringsIt() throws {
        let model = makeModel()
        model.openProject(F.path)
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        #expect(page.revealedIdeaId == nil)
        // Another idea arriving first changes nothing; the one asked for shows.
        model.apply(.ideaUpdated(F.ideas[0]))
        #expect(page.revealedIdeaId == nil)
        model.apply(.ideaUpdated(F.ideas[2]))
        #expect(page.revealedIdeaId == Self.ideaId)
        #expect(page.keyboardRequest == Self.request(1))
        // The state that follows does not show it a second time.
        model.apply(.projectState(F.state()))
        #expect(page.revealToken == 1)
    }

    @Test func anotherCardOrADiscussionEndsTheOutline() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        // A card the window focuses by itself before the shown one takes the keyboard ends nothing.
        page.ideaKeyboardChanged(F.ideas[1].id, has: true)
        #expect(page.revealedIdeaId == Self.ideaId)
        page.ideaKeyboardChanged(F.ideas[1].id, has: false)
        page.ideaKeyboardChanged(Self.ideaId, has: true)
        #expect(page.revealedIdeaId == Self.ideaId, "its own card keeps it")
        page.ideaKeyboardChanged(F.ideas[0].id, has: false)
        #expect(page.ideaWithKeyboard == Self.ideaId, "another card letting go changes nothing")
        page.revealedCardFrame = CGRect(x: 0, y: 0, width: 10, height: 10)
        click(Self.row, in: model)
        #expect(page.revealedCardFrame != nil, "the same idea keeps its measured frame")
        page.ideaKeyboardChanged(Self.ideaId, has: true)
        page.ideaKeyboardChanged(F.ideas[0].id, has: true)
        #expect(page.revealedIdeaId == nil)
        #expect(page.revealedCardFrame == nil, "a frame of another card is never read as this one's")
        #expect(page.ideaWithKeyboard == F.ideas[0].id)
        page.ideaKeyboardChanged(F.ideas[0].id, has: false)
        #expect(page.ideaWithKeyboard == nil)
        click(Self.row, in: model)
        #expect(page.revealedIdeaId == Self.ideaId)
        model.discussIdea(F.ideas[0].id)
        #expect(page.revealedIdeaId == nil)
    }

    @Test func anotherProjectsPageGivesWayToTheIdeasProject() throws {
        let model = makeModel()
        model.openProject(F.other)
        click(Self.row, in: model)
        #expect(model.selection.projectPath == F.path)
        model.apply(.projectState(F.state(project: F.other, notes: [])))
        #expect(model.projectPage?.revealedIdeaId == nil, "another project's state is not this page's")
        model.apply(.projectState(F.state()))
        #expect(model.projectPage?.revealedIdeaId == Self.ideaId)
    }

    @Test func aGoneIdeaSaysSo() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        click(Self.goneRow, in: model)
        #expect(model.projectPage?.revealedIdeaId == nil)
        #expect(model.toast?.message == ProjectPageStore.ideaGoneMessage)
        // Loaded later, the same.
        let other = makeModel()
        click(Self.goneRow, in: other)
        #expect(other.toast == nil)
        other.apply(.projectState(F.state()))
        #expect(other.toast?.message == ProjectPageStore.ideaGoneMessage)
        #expect(other.projectPage?.revealedIdeaId == nil)
        other.dismissToast()
        other.apply(.projectState(F.state()))
        #expect(other.toast == nil, "said once")
    }

    @Test func aDismissedIdeaIsGoneToo() {
        let model = makeModel()
        model.openProject(F.path)
        let dismissed = F.idea(3, title: "A weekly digest of decided requests", status: .dismissed, age: 1_800)
        model.apply(.projectState(F.state(ideas: [F.ideas[0], dismissed])))
        click(Self.row, in: model)
        #expect(model.toast?.message == ProjectPageStore.ideaGoneMessage)
    }

    @Test func aSupervisorNotSetUpSaysSo() {
        // Known at the click.
        let model = makeModel()
        model.apply(.supervisorBudget(F.budget(.notConfigured)))
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        click(Self.row, in: model)
        #expect(model.toast?.message == ProjectPageStore.notConfiguredMessage)
        #expect(model.projectPage?.revealedIdeaId == nil)
        // Learnt while the ideas load.
        let other = makeModel()
        click(Self.row, in: other)
        other.apply(.supervisorBudget(F.budget(.notConfigured)))
        other.apply(.projectState(F.state()))
        #expect(other.toast?.message == ProjectPageStore.notConfiguredMessage)
        #expect(other.projectPage?.revealedIdeaId == nil)
    }

    @Test func ideasThatNeverArriveStopTheWaitWithANote() throws {
        let clock = Clock()
        let model = makeModel(clock)
        click(Self.row, in: model)
        let page = try #require(model.projectPage)
        clock.now = Fixtures.now.addingTimeInterval(ProjectPageStore.revealWait - 1)
        model.tick()
        #expect(model.toast == nil, "still waiting")
        clock.now = Fixtures.now.addingTimeInterval(ProjectPageStore.revealWait)
        model.tick()
        #expect(model.toast?.message == ProjectPageStore.ideasDidNotLoadMessage)
        model.dismissToast()
        model.apply(.projectState(F.state()))
        #expect(page.revealedIdeaId == nil, "a wait that ended shows nothing later")
        #expect(model.toast == nil)
        model.tick()
        #expect(model.toast == nil)
    }

    @Test func aRowWithNoProjectOpensNothing() {
        let model = makeModel()
        let orphan = S.item(.idea, Self.goneId.uuidString, title: "x", action: .openIdea(Self.goneId))
        model.suggestions.open(SuggestionRowModel(orphan))
        #expect(model.projectPage == nil)
        // An empty path opens nothing, and the page that is open shows nothing of it.
        model.openProject(F.other)
        model.apply(.projectState(F.state(project: F.other)))
        let empty = S.item(.idea, Self.ideaId.uuidString, title: "x", action: .openIdea(Self.ideaId), project: "")
        model.suggestions.open(SuggestionRowModel(empty))
        #expect(model.selection.projectPath == F.other)
        #expect(model.projectPage?.revealedIdeaId == nil)
        #expect(model.toast == nil)
    }

    @Test func theShownCardIsInViewOnlyInsideTheColumn() throws {
        let model = makeModel()
        model.openProject(F.path)
        let page = try #require(model.projectPage)
        #expect(!page.revealedCardIsInView, "nothing measured")
        page.revealedCardFrame = CGRect(x: 0, y: 100, width: 300, height: 120)
        #expect(!page.revealedCardIsInView, "no viewport measured")
        page.ideasViewportHeight = 500
        #expect(page.revealedCardIsInView)
        page.revealedCardFrame = CGRect(x: 0, y: 0, width: 300, height: 900)
        #expect(page.revealedCardIsInView, "a card taller than the column fills it from its top")
        page.revealedCardFrame = CGRect(x: 0, y: 450, width: 300, height: 120)
        #expect(!page.revealedCardIsInView, "cut at the bottom")
        page.revealedCardFrame = CGRect(x: 0, y: -40, width: 300, height: 120)
        #expect(!page.revealedCardIsInView, "cut at the top")
    }

    @Test func aCardMeasuredOutsideTheColumnIsScrolledToAgainAFewTimes() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        #expect(page.scrollToken == 1)
        page.ideasViewportHeight = 500
        let outside = CGRect(x: 0, y: 900, width: 300, height: 120)
        for _ in 0...ProjectPageStore.maxScrollRetries {
            page.revealedCardMeasured(outside)
        }
        #expect(page.scrollToken == 1 + ProjectPageStore.maxScrollRetries, "a few times, never forever")
        page.revealedCardMeasured(CGRect(x: 0, y: 100, width: 300, height: 120))
        #expect(page.scrollToken == 1 + ProjectPageStore.maxScrollRetries)
        click(Self.row, in: model)
        page.revealedCardMeasured(CGRect(x: 0, y: 100, width: 300, height: 120))
        #expect(page.scrollToken == 2 + ProjectPageStore.maxScrollRetries, "in view: nothing more")
        page.revealedCardMeasured(outside)
        #expect(page.scrollToken == 3 + ProjectPageStore.maxScrollRetries, "a new showing may retry again")
    }

    @Test func theCardShowsWhatTheFeedOpened() throws {
        let model = makeModel()
        model.openProject(F.path)
        model.apply(.projectState(F.state()))
        let page = try #require(model.projectPage)
        click(Self.row, in: model)
        let idea = try #require(page.idea(Self.ideaId))
        let card = IdeaCard(model: model, idea: idea, isDiscussing: false)
        #expect(card.isRevealed)
        #expect(card.rationaleLines == nil, "shown whole")
        let other = IdeaCard(model: model, idea: page.ideas[0], isDiscussing: false)
        #expect(!other.isRevealed)
        #expect(other.rationaleLines == IdeaCard.collapsedRationaleLines)
        card.keyboardChanged(true)
        #expect(page.ideaWithKeyboard == Self.ideaId)
    }
}
