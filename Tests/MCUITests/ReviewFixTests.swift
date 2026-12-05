import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// A clock tests can move.
final class TestClock: @unchecked Sendable {
    var date = Fixtures.now

    func advance(_ seconds: TimeInterval) {
        date = date.addingTimeInterval(seconds)
    }
}

/// Fix round 1: I1–I5 and M1–M4.
@MainActor
struct ReviewFixTests {
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel(pending: [DecisionRecord] = Fixtures.decisions) -> AppModel {
        let sent = sent
        let clock = clock
        let model = AppModel(now: Fixtures.now, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        return model
    }

    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    // MARK: I1 — no decision keys while a text field has focus

    @Test(arguments: [TextInput.search, .reply, .newSessionPrompt])
    func keysAreRefusedWhileEditingText(input: TextInput) {
        let model = makeModel()
        model.setEditing(input, true)
        #expect(model.isEditingText)
        #expect(!press(model, "y"))
        #expect(!press(model, "n"))
        #expect(!press(model, "j"))
        // ⌘ chords are the window's (they never decide anything): they still work.
        #expect(press(model, "f", .command))
        #expect(sent.all.isEmpty)
        model.setEditing(input, false)
        #expect(!model.isEditingText)
        #expect(press(model, "y"))
        #expect(sent.all.count == 1)
    }

    @Test func escapeStillWorksWhileEditing() {
        let model = makeModel()
        model.query = "atelier"
        model.setEditing(.search, true)
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(model.query.isEmpty)
        let blurs = model.blurToken
        #expect(blurs >= 1)
        // The window may take the keyboard back at once: no field counts as edited any more.
        #expect(!model.isEditingText && model.rootTakesKeyboard)
        // Back in the field with nothing left to clear, Escape still hands focus to the window.
        model.setEditing(.search, true)
        #expect(!model.rootTakesKeyboard)
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(model.blurToken > blurs)
    }

    /// Typing in any text input never triggers the window's single-letter shortcuts.
    @Test func plainKeysBelongToWhateverTakesText() {
        for field in [TextInput.search, .reply, .threadMessage, .newSessionPrompt] {
            let model = makeModel()
            model.setEditing(field, true)
            #expect(model.isTextInputFocused)
            for key in ["o", "p", "j", "k", "a", "d", "r", "/"] as [Character] {
                #expect(!press(model, key))
            }
            #expect(sent.all.isEmpty)
            #expect(model.selection.area == .inbox && !model.isShowingProject)
        }
    }

    @Test func editingIsTrackedPerField() {
        let model = makeModel()
        model.setEditing(.search, true)
        model.setEditing(.reply, true)
        model.setEditing(.search, false)
        #expect(model.isEditingText)
        model.setEditing(.reply, false)
        #expect(!model.isEditingText)
    }

    // MARK: I2 — the live view attaches with the raw session name

    @Test func rowKeepsTheRawName() {
        let raw = SessionInfo(id: "s-z", name: "prod\u{200B}", projectPath: "/p/prod", status: .idle, lastActivity: Fixtures.now, task: nil)
        let row = SessionRowModel(raw)
        #expect(row.name == "prod")
        #expect(row.rawName == "prod\u{200B}")
    }

    @Test func sanitizedNameIsNeverAttached() {
        let recorder = LaunchRecorder()
        let raw = SessionInfo(id: "s-z", name: "prod\u{200B}", projectPath: "/p/prod", status: .idle, lastActivity: Fixtures.now, task: nil)
        let model = makeModel()
        model.apply(.event(seq: 2, .sessionUpdated(raw)))
        model.show(.sessions)
        model.select(session: "s-z")
        model.handToTerminal()
        let detail = SessionView(model: model, session: SessionRowModel(raw), host: HostAddress("studio"))
            .environment(\.terminalLauncher, recorder.launcher)
            .environment(\.terminalSystem, .fake())
        let controller = NSHostingController(rootView: detail.frame(width: 600, height: 400))
        controller.view.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        controller.view.layoutSubtreeIfNeeded()
        #expect(recorder.commands.isEmpty)
    }

    // MARK: I3 — one-click approve in the menu bar only for short, clean commands

    @Test func menuBarApprovesOnlyCleanShortCommands() {
        let model = makeModel(pending: [Fixtures.decisions[0], Fixtures.hostile])
        let clean = model.pendingCards[0]
        let hostile = model.pendingCards[1]
        #expect(clean.canApproveInline)
        #expect(clean.inlineDetail.text == "git push origin main")
        #expect(!hostile.canApproveInline)
        #expect(hostile.inlineDetail.hadHiddenCharacters)

        MenuBarRow(model: model, card: hostile, onOpen: {}).approve()
        #expect(sent.all.isEmpty)
        MenuBarRow(model: model, card: clean, onOpen: {}).approve()
        #expect(sent.all == [.decide(id: clean.id, verdict: .allow, message: nil)])
    }

    @Test func longCleanCommandIsNotInlineApprovable() {
        let long = Fixtures.decision(30, session: "s-7f3a", headline: "h", detail: String(repeating: "x", count: 200), age: 1)
        let model = makeModel(pending: [long])
        #expect(model.pendingCards[0].inlineDetail.truncated)
        #expect(!model.pendingCards[0].canApproveInline)
    }

    @Test func menuBarOpenSelectsTheCard() {
        let model = makeModel()
        model.show(.sessions)
        let opened = OpenCounter()
        let card = model.pendingCards[2]
        MenuBarRow(model: model, card: card, onOpen: opened.open).open()
        #expect(opened.count == 1)
        #expect(model.selection.area == .inbox)
        #expect(model.selection.decisionId == card.id)
    }

    // MARK: I4 — explicit environment and resolved tmux

    @Test func localAttachResolvesTmuxAndPassesEnvironment() throws {
        let system = TerminalSystem.fake(
            variables: ["PATH": "/usr/bin:/bin", "HOME": "/Users/me", "SSH_AUTH_SOCK": "/tmp/agent.sock", "LANG": "de_DE.UTF-8", "SECRET": "x"],
            executables: ["/usr/local/bin/tmux"]
        )
        let command = try TerminalCommand.attach(sessionName: "atelier-7f3a", host: nil, system: system).get()
        #expect(command.executable == "/usr/local/bin/tmux")
        #expect(command.arguments == ["-L", "mission-control", "attach", "-t", "=atelier-7f3a"])
        #expect(command.environment == [
            "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "TERM=xterm-256color",
            "LANG=de_DE.UTF-8",
            "HOME=/Users/me",
            "SSH_AUTH_SOCK=/tmp/agent.sock",
        ])
    }

    @Test func tmuxIsFoundOnPathOrReportedMissing() throws {
        let onPath = TerminalSystem.fake(variables: ["PATH": "/nix/bin:/usr/bin"], executables: ["/nix/bin/tmux"])
        #expect(try TerminalCommand.attach(sessionName: "a", host: nil, system: onPath).get().executable == "/nix/bin/tmux")
        let homebrew = TerminalSystem.fake(variables: [:], executables: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"])
        let command = try TerminalCommand.attach(sessionName: "a", host: nil, system: homebrew).get()
        #expect(command.executable == "/opt/homebrew/bin/tmux")
        #expect(command.environment == [
            "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM=xterm-256color",
            "LANG=en_US.UTF-8",
        ])
        let missing = TerminalSystem.fake(variables: ["PATH": "/usr/bin"], executables: [])
        #expect(TerminalCommand.attach(sessionName: "a", host: nil, system: missing) == .failure(.tmuxNotFound))
    }

    @Test func remoteAttachSetsARemotePath() throws {
        let host = try #require(HostAddress("studio.local"))
        let system = TerminalSystem.fake(variables: ["SSH_AUTH_SOCK": "/tmp/a"], executables: [])
        let command = try TerminalCommand.attach(sessionName: "docs-site-9b10", host: host, system: system).get()
        #expect(command.executable == "/usr/bin/ssh")
        #expect(command.arguments == [
            "-t", "--", "studio.local",
            "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L mission-control attach -t '=docs-site-9b10'",
        ])
        #expect(command.environment.contains("SSH_AUTH_SOCK=/tmp/a"))
    }

    @Test func unsafeNameIsReportedAsSuch() {
        #expect(TerminalCommand.attach(sessionName: "a b", host: nil, system: .fake()) == .failure(.unsafeSessionName))
    }

    @Test func currentSystemReadsTheProcess() {
        #expect(TerminalSystem.current.variables["PATH"] != nil)
        #expect(TerminalSystem.current.isExecutable("/bin/sh"))
        #expect(!TerminalSystem.current.isExecutable("/nonexistent/tmux"))
    }

    // MARK: I5 — selection drift after a remote removal

    @Test func remoteRemovalOfTheSelectedCardSettlesBeforeDeciding() {
        let model = makeModel()
        #expect(model.selectedCard?.id == Fixtures.id(1))
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.isSettling)
        #expect(!press(model, "y"))
        model.approveSelected()
        model.denySelected(message: nil)
        #expect(sent.all.isEmpty)
        clock.advance(0.7)
        #expect(!model.isSettling)
        #expect(press(model, "y"))
        #expect(sent.all == [.decide(id: Fixtures.id(2), verdict: .allow, message: nil)])
    }

    @Test func movingEndsTheSettling() {
        let model = makeModel()
        model.select(decision: Fixtures.id(1))
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.isSettling)
        model.moveSelection(by: 0)
        #expect(!model.isSettling)
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[1], .allowed))))
        #expect(model.isSettling)
        model.select(decision: Fixtures.id(3))
        #expect(!model.isSettling)
    }

    @Test func userDecisionsAndOtherRemovalsDoNotSettle() {
        let model = makeModel()
        model.approveSelected()
        #expect(!model.isSettling)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[2], .allowed))))
        #expect(!model.isSettling)
    }

    // MARK: M1 — in-flight verdicts survive snapshots

    @Test func snapshotDoesNotResurrectAnInFlightCard() {
        let model = makeModel()
        model.approveSelected()
        model.apply(.event(seq: 5, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        #expect(!model.pending.contains { $0.id == Fixtures.id(1) })
        model.decide(id: Fixtures.id(1), verdict: .deny)
        // The snapshot still lists it, so the verdict is re-sent once; a second verdict never is.
        #expect(sent.all == [
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
        ])
        model.apply(.event(seq: 6, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.toast == nil)
    }

    @Test func snapshotWithoutTheRecordForgetsTheVerdict() {
        let model = makeModel()
        model.approveSelected()
        model.apply(.event(seq: 5, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.event(seq: 6, .decisionCreated(Fixtures.decisions[0])))
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
    }

    // MARK: M2 — offline disables deciding

    @Test func offlineRefusesDecisions() {
        let model = makeModel()
        model.apply(.failed("ssh: connect timed out"))
        #expect(!model.canDecide)
        #expect(!press(model, "y"))
        #expect(!press(model, "n"))
        #expect(!press(model, "r"))
        model.approveSelected()
        model.decide(id: Fixtures.id(2), verdict: .deny)
        model.beginReply()
        #expect(!model.isReplying)
        #expect(sent.all.isEmpty)
        #expect(model.pending.count == 3)
        model.apply(.connected)
        #expect(model.canDecide)
    }

    // MARK: M3 — derived data built in the model

    @Test func cardsVersionChangesOnlyWithTheCards() {
        let model = makeModel()
        let before = model.cardsVersion
        model.apply(.event(seq: 2, .sessionUpdated(Fixtures.sessions[3])))
        #expect(model.cardsVersion == before)
        model.approveSelected()
        #expect(model.cardsVersion == before + 1)
    }

    @Test func projectChoicesAreSanitized() {
        let model = makeModel()
        model.apply(.projects([ProjectInfo(name: "evil\u{1B}[31m", path: "/p/\u{202E}x")]))
        #expect(model.projectChoices == [ProjectChoiceModel(id: "/p/\u{202E}x", name: "evil", path: "/p/x")])
    }

    @Test func decidedRowsAreReusedById() {
        let model = makeModel()
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.decided[0])))
        let first = model.decidedRows
        model.apply(.event(seq: 3, .sessionUpdated(Fixtures.sessions[0])))
        #expect(model.decidedRows == first)
        #expect(model.decidedRowCache.count == 1)
    }

    @Test func aRepeatedResolutionReplacesTheDecidedRow() {
        let model = makeModel()
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed, by: .rule("r")))))
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .expired, by: .rule("r")))))
        #expect(model.decided.count == 1)
        #expect(model.decidedRows.map(\.status) == [.expired])
    }

    // MARK: M4 — ⌘N while replying keeps the reply

    @Test func newSessionWhileReplyingKeepsTheReply() {
        let model = makeModel()
        model.beginReply()
        model.replyDraft = "half a sentence"
        #expect(press(model, "n", .command))
        #expect(model.isComposingSession)
        model.cancelNewSession()
        #expect(model.isReplying)
        #expect(model.replyDraft == "half a sentence")
    }
}

@MainActor
final class OpenCounter {
    private(set) var count = 0

    func open() {
        count += 1
    }
}

extension TerminalSystem {
    static func fake(variables: [String: String] = [:], executables: Set<String> = ["/opt/homebrew/bin/tmux"]) -> TerminalSystem {
        TerminalSystem(variables: variables, isExecutable: { executables.contains($0) })
    }
}
