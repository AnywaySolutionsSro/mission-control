import CryptoKit
import Foundation
import MCProtocol
import Testing
@testable import MCUI

extension AppModel {
    /// Test: the host reports the selected session (or `sessionId`) handed to a terminal, or back.
    func handToTerminal(_ drive: SessionDrive = .terminal, of sessionId: String? = nil) {
        guard let id = sessionId ?? selection.sessionId, let info = sessions.first(where: { $0.id == id }) else { return }
        apply(.sessionUpdated(info.with(drive: drive)))
    }
}

/// Spec §6.9 in the client: "Open in terminal" (⌘T) goes at once for an idle session and asks
/// first for a working one; the drive the host reports swaps the composer for the terminal.
@MainActor
struct HandoffModelTests {
    static let idle = "s-e5d2"
    static let working = "s-9b10"
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel(open id: String? = HandoffModelTests.idle, signer: FakePresenceSigner? = nil) -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.presenceSigner = signer
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        if let id {
            model.select(session: id)
        }
        return model
    }

    var handoffs: [ClientMessage] {
        sent.all.filter {
            switch $0 {
            case .openInTerminal, .returnFromTerminal: true
            default: false
            }
        }
    }

    /// Past the shortest wait between the question and its yes.
    func waitForTheYes() {
        clock.advance(AppModel.terminalConfirmDelay + 0.05)
    }

    // MARK: Open

    /// Spec §8a.6: open in a terminal (idle) is one chord, with no confirmation step.
    @Test func commandTOnAnIdleSessionOpensItAtOnce() {
        let model = makeModel()
        #expect(model.handle(KeyInput(key: "t", modifiers: .command)))
        #expect(handoffs == [.openInTerminal(sessionId: Self.idle, interrupt: false, proof: nil)])
        #expect(model.pendingTerminalOpen == nil)
        #expect(model.isHandingOff(Self.idle))
    }

    @Test func aWorkingSessionAsksFirstAndOpensOnlyOnTheYes() {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        #expect(handoffs.isEmpty)
        #expect(model.pendingTerminalOpen == Self.working)
        // A yes at once is not taken: the question stays.
        model.confirmOpenInTerminal()
        #expect(handoffs.isEmpty)
        #expect(model.pendingTerminalOpen == Self.working)
        waitForTheYes()
        model.confirmOpenInTerminal()
        #expect(handoffs == [.openInTerminal(sessionId: Self.working, interrupt: true, proof: nil)])
        #expect(model.pendingTerminalOpen == nil)
        // A yes with nothing asked sends nothing.
        model.confirmOpenInTerminal()
        #expect(handoffs.count == 1)
    }

    /// Two quick presses (or a held key) never interrupt: the second comes before the
    /// question could be read. A later ⌘T is the yes; Cancel keeps the session here.
    @Test func twoPressesAtOnceAreNotAYes() {
        let model = makeModel(open: Self.working)
        #expect(model.perform(.toggleTerminal))
        #expect(model.perform(.toggleTerminal))
        #expect(handoffs.isEmpty)
        #expect(model.pendingTerminalOpen == Self.working)
        model.cancelOpenInTerminal()
        #expect(model.pendingTerminalOpen == nil)
        #expect(model.perform(.toggleTerminal))
        clock.advance(0.5)
        #expect(model.perform(.toggleTerminal))
        #expect(handoffs == [.openInTerminal(sessionId: Self.working, interrupt: true, proof: nil)])
    }

    /// The question lasts as long as "End this session?": then the clock closes it, and a
    /// ⌘T on a stale one only asks again.
    @Test func theQuestionExpiresLikeEndSession() throws {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        clock.advance(AppModel.endConfirmWindow)
        #expect(model.perform(.toggleTerminal))
        #expect(handoffs.isEmpty)
        let asked = try #require(model.terminalAsk)
        #expect(asked.askedAt == clock.date)
        clock.advance(AppModel.endConfirmWindow - 0.1)
        model.tick()
        #expect(model.pendingTerminalOpen == Self.working)
        clock.advance(0.1)
        model.tick()
        #expect(model.pendingTerminalOpen == nil)
        // A yes to a question past its window sends nothing.
        model.openInTerminal(sessionId: Self.working)
        clock.advance(AppModel.endConfirmWindow)
        model.confirmOpenInTerminal()
        #expect(handoffs.isEmpty)
        #expect(model.pendingTerminalOpen == nil)
    }

    @Test func anotherSessionOrAreaClosesTheQuestion() {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        model.select(session: Self.idle)
        #expect(model.pendingTerminalOpen == nil)
        model.select(session: Self.working)
        model.openInTerminal(sessionId: Self.working)
        model.show(.inbox)
        #expect(model.pendingTerminalOpen == nil)
    }

    /// The yes is checked again when given: a turn that ended meanwhile is not interrupted,
    /// and a session that went, an agent no longer known, or a dropped link sends nothing.
    @Test func theYesIsCheckedAgainWhenGiven() throws {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        let info = try #require(model.sessions.first { $0.id == Self.working })
        model.apply(.sessionUpdated(info.with(status: .idle, lastActivity: Fixtures.now)))
        waitForTheYes()
        model.confirmOpenInTerminal()
        #expect(handoffs == [.openInTerminal(sessionId: Self.working, interrupt: false, proof: nil)])

        let gone = makeModel(open: Self.working)
        gone.openInTerminal(sessionId: Self.working)
        gone.apply(.sessionRemoved(id: Self.working))
        #expect(gone.pendingTerminalOpen == nil)
        gone.confirmOpenInTerminal()

        let offline = makeModel(open: Self.working)
        offline.openInTerminal(sessionId: Self.working)
        offline.apply(.reconnecting(attempt: 1))
        waitForTheYes()
        offline.confirmOpenInTerminal()

        let strange = makeModel(open: Self.working)
        strange.openInTerminal(sessionId: Self.working)
        let base = try #require(strange.sessions.first { $0.id == Self.working })
        strange.apply(.sessionUpdated(SessionInfo(
            id: base.id, name: base.name, projectPath: base.projectPath, status: .working, lastActivity: Fixtures.now,
            task: nil, agent: .unknown)))
        waitForTheYes()
        strange.confirmOpenInTerminal()
        #expect(handoffs.count == 1)
    }

    /// An open or a return is on its way until the drive shows it, an error comes, the link
    /// drops or its window passes: meanwhile nothing more is sent.
    @Test func oneHandOffAtATimeUntilTheDriveChanges() {
        let model = makeModel()
        model.openInTerminal(sessionId: Self.idle)
        model.openInTerminal(sessionId: Self.idle)
        #expect(handoffs.count == 1)
        // A session update that does not change the drive keeps it waiting.
        model.handToTerminal(.structured)
        #expect(model.isHandingOff(Self.idle))
        model.apply(.error("not available"))
        #expect(!model.isHandingOff(Self.idle))
        model.openInTerminal(sessionId: Self.idle)
        #expect(handoffs.count == 2)
        model.handToTerminal()
        #expect(!model.isHandingOff(Self.idle))
        model.returnFromTerminal(sessionId: Self.idle)
        model.returnFromTerminal(sessionId: Self.idle)
        #expect(handoffs.count == 3)
        #expect(model.isHandingOff(Self.idle))
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.isHandingOff(Self.idle))
        model.apply(.connected)
        model.returnFromTerminal(sessionId: Self.idle)
        clock.advance(AppModel.commandAnswerWindow - 1)
        model.tick()
        #expect(model.isHandingOff(Self.idle))
        clock.advance(1)
        model.tick()
        #expect(!model.isHandingOff(Self.idle))
        // A session that went takes its flight with it.
        model.returnFromTerminal(sessionId: Self.idle)
        model.apply(.sessionRemoved(id: Self.idle))
        #expect(model.terminalFlights.isEmpty)
    }

    /// A host that names no drive drives the session itself: an open still waits for the terminal.
    @Test func anUpdateWithoutADriveKeepsAnOpenWaiting() throws {
        let model = makeModel()
        model.openInTerminal(sessionId: Self.idle)
        let info = try #require(model.sessions.first { $0.id == Self.idle })
        model.apply(.sessionUpdated(info.with(drive: nil).with(title: "renamed")))
        #expect(model.isHandingOff(Self.idle))
        #expect(!model.isInTerminal(Self.idle))
    }

    /// ⌘T does nothing while a sheet covers the window.
    @Test func commandTWaitsUnderASheet() {
        let model = makeModel()
        model.open(.context, sessionId: Self.idle)
        #expect(!model.perform(.toggleTerminal))
        model.closePanel()
        model.beginNewSession()
        #expect(!model.perform(.toggleTerminal))
        #expect(handoffs.isEmpty)
    }

    /// The MCP servers sheet and the full table view are sheets too: the session's chords
    /// leave the session behind them alone. ⌘K still closes a palette that is open.
    @Test func theSessionsChordsWaitUnderTheMcpSheetAndTheTableView() {
        let model = makeModel(open: Self.working)
        model.apply(hostFeatures: [.structuredSessions, .mcpServers])
        let chords: [KeyIntent] = [.toggleTerminal, .interrupt, .endSession, .renameSession, .openPalette]
        model.openMcpServers(projectPath: nil)
        #expect(model.mcp.sheet != nil && model.hasOpenSheet)
        #expect(chords.allSatisfy { !model.perform($0) })
        model.mcp.close()
        model.git.sheet = GitSheet(target: .project(path: "/p"))
        #expect(model.hasOpenSheet && chords.allSatisfy { !model.perform($0) })
        model.git.sheet = nil
        model.git.preview = GitFixtures.preview
        #expect(model.hasOpenSheet && chords.allSatisfy { !model.perform($0) })
        model.git.preview = nil
        model.tableViewChanged(true)
        #expect(chords.allSatisfy { !model.perform($0) })
        #expect(handoffs.isEmpty && !sent.all.contains { if case .interrupt = $0 { true } else { false } })
        model.tableViewChanged(false)
        #expect(model.perform(.openPalette) && model.palette != nil)
        model.tableViewChanged(true)
        #expect(model.perform(.openPalette) && model.palette == nil)
        model.tableViewChanged(false)
        #expect(model.perform(.interrupt))
        #expect(model.perform(.renameSession))
    }

    /// A hand-off is never queued: offline, for an unknown agent or a session already in a
    /// terminal, nothing is sent.
    @Test func nothingIsSentThatCannotBeActedOn() {
        let offline = makeModel()
        offline.apply(.reconnecting(attempt: 1))
        offline.openInTerminal(sessionId: Self.idle)
        offline.returnFromTerminal(sessionId: Self.idle)
        let model = makeModel()
        model.openInTerminal(sessionId: "s-nope")
        let strange = SessionInfo(
            id: "s-u", name: "odd-u", projectPath: "/p/odd", status: .idle, lastActivity: Fixtures.now, task: nil,
            agent: .unknown)
        model.apply(.sessionUpdated(strange))
        model.openInTerminal(sessionId: "s-u")
        model.handToTerminal()
        model.openInTerminal(sessionId: Self.idle)
        #expect(handoffs.isEmpty)
        // Return only from a terminal.
        model.returnFromTerminal(sessionId: Self.working)
        #expect(handoffs.isEmpty)
    }

    /// From a laptop the request is signed over exactly this session and this interrupt; a
    /// declined Touch ID sends nothing, says why, and leaves nothing on its way.
    @Test func fromALaptopTheRequestCarriesAPresenceProof() async {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        model.openInTerminal(sessionId: Self.idle)
        // On its way from the press: a second press while Touch ID asks starts no second signature.
        #expect(model.isHandingOff(Self.idle))
        #expect(model.perform(.toggleTerminal))
        #expect(await until { !handoffs.isEmpty })
        #expect(signer.signed.count == 1)
        #expect(signer.signed == [.openInTerminal(sessionId: Self.idle, interrupt: false)])
        guard case .openInTerminal(Self.idle, false, let proof?) = handoffs.first else {
            Issue.record("no proof")
            return
        }
        let message = PresenceStatement.openInTerminal(sessionId: Self.idle, interrupt: false).message(signedAt: proof.signedAt)
        let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature)
        #expect(signature.map { signer.key.publicKey.isValidSignature($0, for: message) } == true)

        signer.declines = true
        let declined = makeModel(open: Self.working, signer: signer)
        declined.openInTerminal(sessionId: Self.working)
        waitForTheYes()
        declined.confirmOpenInTerminal()
        #expect(await until { declined.toast != nil })
        #expect(declined.toast?.message == AppModel.presenceRefusedMessage)
        #expect(signer.signed.last == .openInTerminal(sessionId: Self.working, interrupt: true))
        #expect(!declined.isHandingOff(Self.working))
        #expect(handoffs.count == 1)
    }

    /// A return goes out without a proof and without a prompt. Only when the host answers
    /// that the terminal's agent still runs does the laptop sign it and send it again.
    @Test func aReturnIsSignedOnlyWhenTheHostAsks() async throws {
        let signer = FakePresenceSigner()
        let inTerminal = try #require(Fixtures.sessions.first { $0.id == Self.idle }).with(drive: .terminal)
        let required = ServerMessage.failure(HostError(
            .presenceRequired, message: "Not done: confirm it with Touch ID on the laptop.",
            subject: HostErrorSubject(request: RequestName.returnFromTerminal, sessionId: Self.idle)))
        let model = makeModel(signer: signer)
        model.apply(.event(seq: 2, .sessionUpdated(inTerminal)))
        model.returnFromTerminal(sessionId: Self.idle)
        // The agent had exited: the host returns the session, and nobody was asked anything.
        #expect(handoffs == [.returnFromTerminal(sessionId: Self.idle)])
        #expect(signer.signed.isEmpty)
        #expect(model.isHandingOff(Self.idle))

        // The agent still runs: the host asks, the laptop signs, and the same return goes again.
        model.apply(required)
        #expect(model.toast == nil)
        #expect(model.isHandingOff(Self.idle))
        #expect(await until { handoffs.count == 2 })
        #expect(signer.signed == [.returnFromTerminal(sessionId: Self.idle)])
        guard case .returnFromTerminal(Self.idle, let proof?) = handoffs.last else {
            Issue.record("no proof")
            return
        }
        let message = PresenceStatement.returnFromTerminal(sessionId: Self.idle).message(signedAt: proof.signedAt)
        let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature)
        #expect(signature.map { signer.key.publicKey.isValidSignature($0, for: message) } == true)

        // Declined: nothing more is sent, and the return is over.
        signer.declines = true
        model.apply(required)
        #expect(await until { model.toast?.message == AppModel.presenceRefusedMessage })
        #expect(!model.isHandingOff(Self.idle))
        #expect(handoffs.count == 2)
    }

    /// The refusal is only shown when nothing can be signed: no key on this Mac, no return
    /// on its way, or a refusal about another session.
    @Test func aPresenceRefusalNobodyCanAnswerEndsTheReturn() throws {
        let inTerminal = try #require(Fixtures.sessions.first { $0.id == Self.idle }).with(drive: .terminal)
        func required(_ sessionId: String) -> ServerMessage {
            .failure(HostError(
                .presenceRequired, message: "Not done: confirm it with Touch ID on the laptop.",
                subject: HostErrorSubject(request: RequestName.returnFromTerminal, sessionId: sessionId)))
        }
        let model = makeModel()
        model.apply(.event(seq: 2, .sessionUpdated(inTerminal)))
        model.returnFromTerminal(sessionId: Self.idle)
        // About another session: this return goes on waiting.
        model.apply(required(Self.working))
        #expect(model.isHandingOff(Self.idle))
        model.apply(required(Self.idle))
        #expect(!model.isHandingOff(Self.idle))
        #expect(model.toast?.message == "Not done: confirm it with Touch ID on the laptop.")
        #expect(handoffs == [.returnFromTerminal(sessionId: Self.idle)])
        // With a key but no return on its way, nothing is signed or sent.
        let signer = FakePresenceSigner()
        let idle = makeModel(signer: signer)
        idle.apply(required(Self.idle))
        #expect(signer.signed.isEmpty)
        #expect(handoffs.count == 1)
    }

    /// Nothing the agent wrote reaches the message: a hostile title or task is not in it,
    /// only the id is.
    @Test func theRequestNamesTheSessionByIdOnly() {
        let model = makeModel(open: nil)
        let hostile = SessionInfo(
            id: "s-h", name: "x-h", projectPath: "/p/x", status: .idle, lastActivity: Fixtures.now,
            task: "$(touch /tmp/pwned) \u{1B}[31m; rm -rf ~", title: "`reboot`\u{202E}")
        model.apply(.sessionUpdated(hostile))
        model.select(session: "s-h")
        model.openInTerminal(sessionId: "s-h")
        #expect(handoffs == [.openInTerminal(sessionId: "s-h", interrupt: false, proof: nil)])
    }

    // MARK: Drive

    /// The terminal and its bar replace the conversation in the same update as the drive:
    /// the watch stops, the composer gives up the keyboard and cannot take it back.
    @Test func theDriveSwapsTheComposerForTheTerminalInOneUpdate() {
        let model = makeModel()
        #expect(model.focusComposer())
        #expect(model.watchTarget == Self.idle)
        model.handToTerminal()
        #expect(model.showsLiveTerminal)
        #expect(!model.isComposerFocused)
        #expect(model.watchTarget == nil)
        #expect(sent.all.last == .unwatchTimeline(sessionId: Self.idle))
        #expect(!model.focusComposer())
        #expect(!model.rootTakesKeyboard)
        // ⌘T returns.
        #expect(model.perform(.toggleTerminal))
        #expect(handoffs.last == .returnFromTerminal(sessionId: Self.idle))
        model.handToTerminal(.structured)
        #expect(!model.showsLiveTerminal)
        #expect(model.watchTarget == Self.idle)
        // Back from the terminal, the composer has the keyboard again.
        #expect(model.isComposerFocused)
    }

    /// Only the shown session coming back takes the keyboard to its composer.
    @Test func anotherSessionComingBackLeavesTheKeyboardAlone() {
        let model = makeModel()
        // The shown session's composer has the keyboard; the conversation takes it here.
        model.isComposerFocused = false
        let before = model.focus
        model.handToTerminal(of: Self.working)
        model.handToTerminal(.structured, of: Self.working)
        #expect(!model.isComposerFocused)
        #expect(model.focus == before)
        // Offline for good, the composer takes no text, so it takes no focus either.
        model.handToTerminal()
        model.apply(.failed("no route"))
        model.handToTerminal(.structured)
        #expect(!model.isComposerFocused)
    }

    /// The terminal attaches by the session's tmux name through an argument array; a name a
    /// shell could misread is refused, never rewritten.
    @Test func aHostileSessionNameIsNeverAttached() {
        for name in ["x; rm -rf ~", "$(id)", "a b", "", "é-x", "a\u{0301}", "x\u{1B}[2J", "../x", String(repeating: "a", count: 65)] {
            let result = TerminalCommand.attach(sessionName: name, host: HostAddress("studio"), system: .fake())
            #expect(result == .failure(.unsafeSessionName), "\(name)")
        }
        guard case .success(let command) = TerminalCommand.attach(sessionName: "atelier-7f3a", host: nil, system: .fake())
        else {
            Issue.record("a plain name attaches")
            return
        }
        #expect(command.arguments.suffix(2) == ["-t", "=atelier-7f3a"])
        // A leading dash is never read as an option: the target always starts with `=`.
        if case .success(let dashed) = TerminalCommand.attach(sessionName: "-x", host: nil, system: .fake()) {
            #expect(dashed.arguments.last == "=-x")
        }
    }
}
