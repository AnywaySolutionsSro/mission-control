import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Spec §8a.6: each common loop, played as key chords through the model on a scripted host.
/// The chord count is the assertion, with what the host is sent at the end of it; every
/// count is also within what the spec's table allows Octopod.
@MainActor
@Suite(.timeLimit(.minutes(15)))
struct KeystrokeLoopTests {
    /// The loops these tests play: `everyLoopOfTheSpecHasATest` holds them to the spec.
    static let covered: [EfficiencyLoop] = [
        .reply, .replyWhileWorking, .approve, .approveForSession, .denyWithNote, .answerQuestion, .interrupt, .cycleMode,
        .slashCommand, .mention, .recall, .nextSession, .jumpAndApprove, .startSession, .terminal, .rewind,
    ]

    static let id = LoopHarness.approvalId
    static let shown = LoopHarness.shown

    static let commandReturn = KeyInput(key: KeyInput.return.key, modifiers: .command)
    static let controlTab = KeyInput(key: KeyInput.tab.key, modifiers: .control)
    static let commandN = KeyInput(key: "n", modifiers: .command)
    static let commandT = KeyInput(key: "t", modifiers: .command)

    /// Plays `chords` (with `typing`) and checks the count against the spec's row.
    func loop(
        _ row: EfficiencyLoop, _ harness: LoopHarness, chords: [KeyInput], typing: [String] = []
    ) -> (chords: Int, outbox: [ClientMessage]) {
        let result = KeyScript.run(chords, typing: typing, on: harness.model)
        #expect(result.chords <= row.allowed, "\(row.rawValue): \(result.chords) chords, the spec allows \(row.allowed)")
        return result
    }

    @Test func everyLoopOfTheSpecHasATest() {
        #expect(EfficiencyLoops.specRows.count == 16)
        #expect(Set(EfficiencyLoops.specRows) == Set(EfficiencyLoop.allCases.map(\.rawValue)))
        #expect(Set(Self.covered) == Set(EfficiencyLoop.allCases))
        #expect(EfficiencyLoop.allCases.allSatisfy { $0.allowed > 0 })
    }

    // MARK: Replies

    @Test func replyIsOneChord() {
        let h = LoopHarness()
        let r = loop(.reply, h, chords: [.return], typing: ["fix the test"])
        #expect(r.chords == 1)
        #expect(r.outbox.count == 1)
        #expect(r.outbox.last?.sentText == "fix the test")
        #expect(h.model.focus.current == .composer(sessionId: Self.shown))
    }

    /// Return goes straight to the running turn: no interrupt first and no local queue.
    @Test func replyWhileWorkingIsStillOneChord() {
        let h = LoopHarness(status: .working)
        let r = loop(.replyWhileWorking, h, chords: [.return], typing: ["also the README"])
        #expect(r.chords == 1)
        #expect(r.outbox.count == 1)
        guard case .sendText(let session, let text, _, _, let queue) = r.outbox.last else {
            Issue.record("no sendText")
            return
        }
        #expect(session == Self.shown && text == "also the README")
        #expect(queue != true)
    }

    @Test func recallAndResendIsTwoChords() {
        let h = LoopHarness()
        _ = KeyScript.run([.return], typing: ["fix the test"], on: h.model)
        let r = loop(.recall, h, chords: [.up, .return])
        #expect(r.chords == 2)
        #expect(r.outbox.map(\.sentText) == ["fix the test"])
    }

    // MARK: Approvals

    func onTheCard(_ h: LoopHarness) {
        #expect(h.model.jumpToApproval())
        #expect(h.model.focus.current == .approval(Self.id))
    }

    @Test func approveIsOneChord() {
        let h = LoopHarness(pending: true)
        onTheCard(h)
        let r = loop(.approve, h, chords: [.character("y")])
        #expect(r.chords == 1)
        #expect(r.outbox == [.decide(id: Self.id, verdict: .allow, message: nil)])
    }

    @Test func approveForSessionIsOneChord() {
        let h = LoopHarness(pending: true)
        onTheCard(h)
        let r = loop(.approveForSession, h, chords: [.character("a")])
        #expect(r.chords == 1)
        #expect(r.outbox == [.decide(id: Self.id, verdict: .allow, message: nil, scope: .session)])
    }

    @Test func denyWithANoteIsTwoChords() {
        let h = LoopHarness(pending: true)
        onTheCard(h)
        let r = loop(.denyWithNote, h, chords: [.character("n"), .return], typing: ["not this file"])
        #expect(r.chords == 2)
        #expect(r.outbox == [.decide(id: Self.id, verdict: .deny, message: "not this file")])
    }

    /// ⌘↩ from another session opens the one that waits with its card focused; `y` approves.
    @Test func jumpToTheWaitingSessionAndApproveIsTwoChords() {
        let h = LoopHarness(waiting: true, showing: LoopHarness.next)
        let r = loop(.jumpAndApprove, h, chords: [Self.commandReturn, .character("y")])
        #expect(r.chords == 2)
        #expect(h.model.selection.sessionId == LoopHarness.waiting)
        #expect(r.outbox.last == .decide(id: Self.id, verdict: .allow, message: nil))
    }

    /// One digit answers a single-choice question: fewer chords than the spec's two.
    @Test func answeringAOneQuestionPromptIsOneChord() {
        let h = LoopHarness()
        let prompt = QuestionPrompt(items: [
            QuestionItem(
                question: "Which branch?", header: "Branch",
                options: [QuestionOption(label: "main", description: nil, recommended: false), QuestionOption(label: "release", description: nil, recommended: false)], multiSelect: false),
        ])
        let question = DecisionRecord(
            id: LoopHarness.questionId, sessionId: Self.shown, requestId: "r-2", toolName: "AskUserQuestion",
            headline: "loops · Claude asks: Which branch?", detail: prompt.plainText, status: .pending, decidedBy: nil,
            reason: nil, createdAt: LoopHarness.start, decidedAt: nil, question: prompt)
        h.model.apply(.event(seq: 2, .decisionCreated(question)))
        #expect(h.model.jumpToApproval())
        let r = loop(.answerQuestion, h, chords: [.character("2")])
        #expect(r.chords == 1)
        #expect(r.outbox == [.answerQuestion(id: LoopHarness.questionId, answers: [QuestionAnswer(selected: [1])])])
    }

    // MARK: The turn and the mode

    @Test func interruptIsOneChord() {
        let h = LoopHarness(status: .working)
        let r = loop(.interrupt, h, chords: [.escape])
        #expect(r.chords == 1)
        #expect(r.outbox == [.interrupt(sessionId: Self.shown)])
    }

    @Test func cyclingTheModeIsOneChord() {
        let h = LoopHarness()
        let r = loop(.cycleMode, h, chords: [.backtab])
        #expect(r.chords == 1)
        guard case .setSessionMode(let session, let mode, _) = r.outbox.last else {
            Issue.record("no setSessionMode: \(r.outbox)")
            return
        }
        #expect(session == Self.shown && mode == .acceptEdits)
    }

    // MARK: Completion

    @Test func slashCommandByPrefixIsThreeChords() {
        let h = LoopHarness()
        let r = loop(.slashCommand, h, chords: [.character("/"), .tab, .return], typing: ["com"])
        #expect(r.chords == 3)
        #expect(r.outbox.map(\.sentText) == ["/compact"], "\(r.outbox) draft=\(h.model.composerDraft(for: Self.shown))")
    }

    /// `@`, the prefix, the host's file results, Tab: one mention of the file in the draft.
    @Test func mentionByPrefixIsTwoChords() async {
        let h = LoopHarness()
        let first = KeyScript.run([.character("@")], typing: ["Host"], on: h.model)
        await h.answerFileSearch([FileMatch(path: "Sources/HostEngine.swift", isDirectory: false)])
        let second = KeyScript.run([.tab], on: h.model)
        let chords = first.chords + second.chords
        #expect(chords == 2 && chords <= EfficiencyLoop.mention.allowed)
        let mentions = h.model.draftMentions(for: Self.shown)
        #expect(mentions.map(\.kind) == [.file])
        #expect(mentions.first?.path == "Sources/HostEngine.swift")
        #expect(second.outbox.isEmpty)
    }

    // MARK: Sessions

    @Test func switchSessionIsOneChord() {
        let h = LoopHarness()
        let r = loop(.nextSession, h, chords: [Self.controlTab])
        #expect(r.chords == 1)
        #expect(h.model.selection.sessionId == LoopHarness.next)
        #expect(h.model.focus.current == .composer(sessionId: LoopHarness.next))
    }

    /// ⌘N opens the panel on the prompt, in the shown session's project; Return starts it.
    @Test func startASessionIsTwoChords() {
        let h = LoopHarness()
        let r = loop(.startSession, h, chords: [Self.commandN, .return], typing: ["add a README"])
        #expect(r.chords == 2)
        #expect(r.outbox.last?.isStartSession == true, "\(r.outbox) step=\(h.model.newSessionStep)")
        guard case .startSession(let project, let prompt, _, let agent, _, _, _, _, _, _) = r.outbox.last else { return }
        #expect(project == LoopHarness.project)
        #expect(prompt == "add a README")
        // Claude goes as nil: what a host that knows no agent field starts.
        #expect(agent == nil)
    }

    @Test func openInTerminalAndBackAreOneChordEach() {
        let h = LoopHarness()
        let open = loop(.terminal, h, chords: [Self.commandT])
        #expect(open.chords == 1)
        #expect(open.outbox == [.openInTerminal(sessionId: Self.shown, interrupt: false, proof: nil)])
        h.model.handToTerminal()
        let back = loop(.terminal, h, chords: [Self.commandT])
        #expect(back.chords == 1)
        #expect(back.outbox == [.returnFromTerminal(sessionId: Self.shown, proof: nil)])
    }

    @Test func rewindIsThreeChords() {
        let h = LoopHarness()
        let r = loop(.rewind, h, chords: [.escape, .escape, .return])
        #expect(r.chords == 3)
        guard case .runCommand(let session, let command, _, _) = r.outbox.last else {
            Issue.record("no runCommand: \(r.outbox)")
            return
        }
        #expect(session == Self.shown)
        #expect(command == .rewindConversation(itemId: "u-2"))
    }
}

extension LoopHarness {
    /// The debounce passes, the search goes out, and the host answers it with `files`.
    func answerFileSearch(_ files: [FileMatch]) async {
        await waitForSleepers(1)
        searchSleep.advance(AppModel.mentionDebounce)
        await waitForSleepers(1)
        guard let request = model.mentionPicker?.requestId else {
            Issue.record("no search asked")
            return
        }
        model.apply(.fileMatches(sessionId: Self.shown, requestId: request, items: files))
    }

    /// Lets the model's search task reach its next sleep (an event wait, not a timer).
    private func waitForSleepers(_ count: Int) async {
        for _ in 0..<10_000 where searchSleep.waiting < count {
            await Task.yield()
        }
    }
}
