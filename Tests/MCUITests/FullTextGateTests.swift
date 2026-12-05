import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// S1: a card's button that sends a text stays disabled until all of that text is drawn.
@MainActor
struct FullTextGateTests {
    typealias Gate = FullTextGate

    // MARK: The gate

    @Test func aLongPayloadMustBeOpenedBeforeItCanBeSent() {
        var gate = Gate(String(repeating: "line\n", count: 40))
        #expect(gate.needsExpanding)
        #expect(!gate.allowsAction)
        #expect(gate.hiddenLines == 32)
        #expect(gate.lineCount == 40)
        gate.expand()
        #expect(gate.allowsAction)
        #expect(gate.expanded)
        #expect(gate.hiddenLines == 0)
        #expect(gate.shownText == gate.text)
    }

    @Test func aShortPayloadNeedsNoOpening() {
        let gate = Gate("one line")
        #expect(gate.allowsAction)
        #expect(!gate.needsExpanding)
        #expect(gate.shownText == "one line")
        #expect(gate.hiddenLines == 0)
        #expect(Gate("").allowsAction && Gate("").lineCount == 0)
    }

    @Test func oneVeryLongLineAlsoNeedsOpening() {
        let gate = Gate(String(repeating: "x", count: 601))
        #expect(!gate.allowsAction)
        #expect(gate.hiddenLines == 0)
        #expect(gate.shownText == String(repeating: "x", count: 600))
    }

    @Test func theLimitsAreExact() {
        #expect(Gate(String(repeating: "x", count: Gate.collapsedBytes)).allowsAction)
        #expect(!Gate(String(repeating: "x", count: Gate.collapsedBytes + 1)).allowsAction)
        let eight = Array(repeating: "l", count: Gate.collapsedLines).joined(separator: "\n")
        #expect(Gate(eight).allowsAction)
        #expect(Gate(eight + "\n").allowsAction)
        #expect(!Gate(eight + "\nl").allowsAction)
        // A ninth line that is only a break still counts: nothing below the fold is ever assumed empty.
        #expect(!Gate(eight + "\n\n").allowsAction)
        #expect(Gate(eight + "\nl").shownText == eight)
    }

    /// Thai and Hindi take three bytes a scalar; the cut never splits a cluster.
    @Test func multiByteTextIsMeasuredInBytesAndCutOnCharacters() {
        let thai = String(repeating: "ก", count: 200)
        #expect(thai.utf8.count == 600 && Gate(thai).allowsAction)
        #expect(!Gate(thai + "ก").allowsAction)
        let hindi = String(repeating: "क्षि", count: 60) // 4 scalars, 12 bytes, one Character each
        let gate = Gate(hindi)
        #expect(!gate.allowsAction)
        #expect(gate.shownText.utf8.count <= Gate.collapsedBytes)
        #expect(gate.shownText.allSatisfy { String($0) == "क्षि" })
        #expect(gate.shownText.count == 50)
        let emoji = String(repeating: "👩‍👩‍👧‍👦", count: 30) // 25 bytes each
        #expect(Gate(emoji).shownText.count == 24)
    }

    /// Zero-width padding is counted, never assumed empty, and the sanitizer drops it first.
    @Test func zeroWidthPaddingCannotPushATailOutOfSight() throws {
        let padded = "ok" + String(repeating: "\u{200B}", count: 300) + "\nrm -rf ~"
        #expect(!Gate(padded).allowsAction)
        let text = try #require(ReplyProposalModel(.replyToSession(sessionId: "s", text: padded))).text
        #expect(text == "ok\nrm -rf ~")
        #expect(Gate(text).allowsAction && Gate(text).shownText == text)
    }

    @Test func otherLineBreaksCountAsLines() {
        let crlf = Array(repeating: "l", count: 9).joined(separator: "\r\n")
        #expect(Gate(crlf).lineCount == 9 && !Gate(crlf).allowsAction)
        let separators = Array(repeating: "l", count: 9).joined(separator: "\u{2028}")
        #expect(!Gate(separators).allowsAction)
    }

    /// The allow-list: the action is allowed exactly when what is drawn is the whole text.
    @Test(arguments: [
        "", "a", String(repeating: "line\n", count: 40), String(repeating: "x", count: 601),
        String(repeating: "x", count: 597) + "…", String(repeating: "ก", count: 201),
        Array(repeating: "l", count: 9).joined(separator: "\n"), "\n\n\n\n\n\n\n\n\n", "a\u{0301}\u{0301}\n" + String(repeating: "é", count: 300),
    ])
    func anActionIsAllowedOnlyWhenTheWholeTextIsDrawn(_ text: String) {
        var gate = Gate(text)
        #expect(gate.allowsAction == (gate.shownText == text))
        #expect(gate.shownText.utf8.count <= text.utf8.count)
        gate.expand()
        #expect(gate.allowsAction && gate.shownText == text)
    }

    @Test func anOpenedGateIsTiedToTheTextThatWasOpened() {
        let long = String(repeating: "line\n", count: 40)
        #expect(Gate.opened(long, openedText: long).allowsAction)
        #expect(!Gate.opened(long, openedText: nil).allowsAction)
        // The message was replaced by a longer one: what was opened before opens nothing now.
        #expect(!Gate.opened(long + "tail", openedText: long).allowsAction)
    }

    @Test func theShowAllLabelCountsLines() {
        #expect(ExpandableText.showAllTitle(Gate(String(repeating: "line\n", count: 40))) == "Show all (40 lines)")
        #expect(ExpandableText.showAllTitle(Gate(String(repeating: "x", count: 601))) == "Show all (1 line)")
    }

    // MARK: The reply card

    func replyModel(_ text: String) -> (AppModel, UUID, ReplyProposalModel, SentMessages) {
        let model = Models.projectPage()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let session = model.projectPageSessions[0].id
        let message = LogoFixtures.proposal(9, .replyToSession(sessionId: session, text: text))
        model.apply(.threadMessage(message))
        return (model, message.id, model.projectPage!.replyProposal(message.id)!, sent)
    }

    @Test func theReplyCardDisablesSendUntilAllIsShown() {
        let (model, id, proposal, sent) = replyModel(String(repeating: "line\n", count: 40))
        var gate = Gate(proposal.text)
        #expect(!ReplyProposalCard.canSend(proposal, in: model, gate: gate))
        // Not shown, so the click sends nothing either.
        ReplyProposalCard(model: model, messageId: id, proposal: proposal).send()
        #expect(sent.all.isEmpty)
        gate.expand()
        #expect(ReplyProposalCard.canSend(proposal, in: model, gate: gate))
        // A gate opened on other text never counts.
        #expect(!ReplyProposalCard.canSend(proposal, in: model, gate: Gate("short")))
    }

    @Test func aShortReplyIsSentAsBefore() {
        let (model, id, proposal, sent) = replyModel("Please rebase.")
        #expect(ReplyProposalCard.canSend(proposal, in: model, gate: Gate(proposal.text)))
        ReplyProposalCard(model: model, messageId: id, proposal: proposal).send()
        #expect(sent.all.count == 1)
    }

    // MARK: The session card

    @Test func theSessionCardDisablesStartUntilAllIsShown() throws {
        let long = String(repeating: "step\n", count: 40)
        let model = Models.projectPage(state: ProjectFixtures.state(thread: [ProjectFixtures.proposal(5, prompt: long)]))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let target = StartTarget.message(Fixtures.id(205))
        let bubble = try #require(model.projectPage?.thread.first)
        let proposal = try #require(bubble.proposal)
        #expect(!ProposalCard.gate(proposal, openedText: nil).allowsAction)
        #expect(ProposalCard.gate(proposal, openedText: proposal.prompt).allowsAction)

        StartSessionButton(model: model, target: target, help: "", canStart: false).open()
        #expect(model.projectPage?.startPicker == nil)
        let keys = StartKeys(model: model, target: target, approvedPrompt: nil)
        #expect(keys.handle(FakeKeyPress(key: KeyEquivalent("s"), modifiers: [])) == .ignored)
        model.openStartPicker(target)
        #expect(keys.handle(FakeKeyPress(key: KeyEquivalent("1"), modifiers: [])) == .ignored)
        #expect(sent.all.isEmpty)

        let open = StartKeys(model: model, target: target, approvedPrompt: proposal.prompt)
        #expect(open.handle(FakeKeyPress(key: KeyEquivalent("1"), modifiers: [])) == .handled)
        #expect(sent.all.contains { if case .startSession(_, let prompt, _, _, _, _, _, _, _, _) = $0 { prompt == proposal.prompt } else { false } })
    }
}

/// S1 round 2: idea cards are gated, and a start re-checks the prompt the gate approved.
@MainActor
struct StartApprovalTests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func opened(ideas: [SupervisorIdea], thread: [ThreadMessage] = []) -> AppModel {
        let model = Models.projectPage(state: F.state(ideas: ideas, thread: thread))
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    var starts: [String?] {
        sent.all.compactMap { if case .startSession(_, let prompt, _, _, _, _, _, _, _, _) = $0 { prompt } else { nil } }
    }

    @Test func anIdeaCardStartsOnlyOnceItsWholePromptWasShown() throws {
        let long = String(repeating: "step\n", count: 40)
        let model = opened(ideas: [F.idea(1, title: "Long", prompt: long)])
        let idea = try #require(model.projectPage?.ideas.first)
        #expect(!IdeaCard.gate(idea, openedText: nil).allowsAction)
        #expect(IdeaCard.gate(idea, openedText: idea.startPrompt).allowsAction)
        #expect(!IdeaCard.gate(idea, openedText: "step").allowsAction)
        let target = StartTarget.idea(idea.id)
        #expect(!model.handleStartKey(KeyInput(key: "s", modifiers: []), target: target, approvedPrompt: nil))
        #expect(model.projectPage?.startPicker == nil)
        #expect(model.handleStartKey(KeyInput(key: "s", modifiers: []), target: target, approvedPrompt: idea.startPrompt))
        #expect(!model.handleStartKey(KeyInput(key: "1", modifiers: []), target: target, approvedPrompt: nil))
        #expect(starts.isEmpty)
        #expect(model.handleStartKey(KeyInput(key: "1", modifiers: []), target: target, approvedPrompt: idea.startPrompt))
        #expect(starts == [idea.startPrompt])
        IdeaCard(model: model, idea: idea, isDiscussing: false).expand()
    }

    /// Thai, Hindi and zero-width padding: the idea card's gate measures the prompt a start sends.
    @Test(arguments: [
        String(repeating: "ก", count: 201), String(repeating: "क्षि", count: 60),
        "ok" + String(repeating: "\u{200B}", count: 300) + String(repeating: "\nrm -rf ~", count: 9),
    ])
    func anIdeasMultiBytePromptIsGatedByWhatIsSent(_ prompt: String) throws {
        let idea = IdeaCardModel(F.idea(2, title: "t", prompt: prompt))
        let gate = IdeaCard.gate(idea, openedText: nil)
        #expect(gate.text == idea.startPrompt)
        #expect(!gate.allowsAction)
        #expect(gate.shownText.utf8.count <= FullTextGate.collapsedBytes)
        #expect(!idea.startPrompt.contains("\u{200B}"))
        #expect(IdeaCard.gate(idea, openedText: idea.startPrompt).shownText == idea.startPrompt)
    }

    @Test func anIdeaWithoutAPromptGatesItsTitleAndRationale() {
        let idea = IdeaCardModel(F.idea(3, title: "Short", rationale: "Why", prompt: nil))
        #expect(IdeaCard.gate(idea, openedText: nil).text == "Short\n\nWhy")
        #expect(IdeaCard.gate(idea, openedText: nil).allowsAction)
    }

    /// The proposal was replaced while its picker was open: the pick starts nothing and says why.
    @Test func aPromptReplacedWhileThePickerIsOpenIsNotStarted() throws {
        let model = opened(ideas: [], thread: [F.proposal(1, prompt: "First prompt")])
        let target = StartTarget.message(Fixtures.id(201))
        model.openStartPicker(target)
        let approved = "First prompt"
        model.apply(.threadMessage(F.proposal(1, prompt: "Second prompt with a hidden tail")))
        #expect(model.projectPage?.startPicker == target)
        StartModePill(model: model, target: target, mode: .rules, approvedPrompt: approved).start()
        #expect(starts.isEmpty)
        #expect(model.toast?.message == AppModel.changedPromptMessage)
        #expect(model.projectPage?.startPicker == nil)
        // The digit keys take the same check.
        model.openStartPicker(target)
        #expect(model.handleStartKey(KeyInput(key: "2", modifiers: []), target: target, approvedPrompt: approved))
        #expect(starts.isEmpty)
        // Read again, it starts.
        model.openStartPicker(target)
        model.startFromSupervisor(target, mode: .rules, approvedPrompt: "Second prompt with a hidden tail")
        #expect(starts == ["Second prompt with a hidden tail"])
    }

    @Test func anUnknownTargetStartsNothingAndSaysNothing() {
        let model = opened(ideas: [])
        model.startFromSupervisor(.idea(Fixtures.id(999)), mode: .rules, approvedPrompt: "x")
        #expect(starts.isEmpty && model.toast == nil)
    }
}

/// Starts and start keys as a card that has shown the whole live prompt sends them.
extension AppModel {
    func startShown(_ target: StartTarget, mode: PermissionMode) {
        startFromSupervisor(target, mode: mode, approvedPrompt: projectPage?.startRequest(target)?.prompt ?? "")
    }

    func handleShownStartKey(_ input: KeyInput, target: StartTarget) -> Bool {
        handleStartKey(input, target: target, approvedPrompt: projectPage?.startRequest(target)?.prompt)
    }
}

/// The shared store as tests about text content use it.
extension CardLayoutStore {
    /// A budget no load reaches: the verdict is about the text alone. The budget itself is
    /// tested with `CardTextLayout.verdict(budget:)`, where `.zero` is always too slow.
    nonisolated static let testBudget: Duration = .seconds(600)

    /// Measures where asked (a snapshot never shows "Checking…") and within `testBudget`,
    /// so a busy machine cannot turn a verdict into `.tooSlow`.
    @MainActor
    static func measureForTests() -> CardLayoutStore {
        shared.measuresInline = true
        shared.measure = { CardTextLayout.verdict($0, width: $1, budget: testBudget) }
        return shared
    }
}

/// Gates on text the sanitizer kept whole, for tests about lines and bytes.
extension FullTextGate {
    @MainActor
    init(_ text: String) {
        self.init(text, intact: true, layout: CardLayoutStore.measureForTests().measureNow(text))
    }

    @MainActor
    static func opened(_ text: String, openedText: String?) -> FullTextGate {
        CardLayoutStore.measureForTests().measureNow(text)
        return opened(text, openedText: openedText, intact: true)
    }
}
