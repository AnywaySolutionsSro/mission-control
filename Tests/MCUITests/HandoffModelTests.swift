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

    func makeModel(open id: String? = HandoffModelTests.idle, signer: FakePresenceSigner? = nil) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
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

    // MARK: Open

    /// Spec §8a.6: open in a terminal (idle) is one chord, with no confirmation step.
    @Test func commandTOnAnIdleSessionOpensItAtOnce() {
        let model = makeModel()
        #expect(model.handle(KeyInput(key: "t", modifiers: .command)))
        #expect(handoffs == [.openInTerminal(sessionId: Self.idle, interrupt: false, proof: nil)])
        #expect(model.pendingTerminalOpen == nil)
    }

    @Test func aWorkingSessionAsksFirstAndOpensOnlyOnTheYes() {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        #expect(handoffs.isEmpty)
        #expect(model.pendingTerminalOpen == Self.working)
        model.confirmOpenInTerminal()
        #expect(handoffs == [.openInTerminal(sessionId: Self.working, interrupt: true, proof: nil)])
        #expect(model.pendingTerminalOpen == nil)
        // A yes with nothing asked sends nothing.
        model.confirmOpenInTerminal()
        #expect(handoffs.count == 1)
    }

    @Test func commandTAgainIsTheYesAndCancelKeepsTheSessionHere() {
        let model = makeModel(open: Self.working)
        #expect(model.perform(.toggleTerminal))
        model.cancelOpenInTerminal()
        #expect(model.pendingTerminalOpen == nil)
        #expect(handoffs.isEmpty)
        #expect(model.perform(.toggleTerminal))
        #expect(model.perform(.toggleTerminal))
        #expect(handoffs == [.openInTerminal(sessionId: Self.working, interrupt: true, proof: nil)])
    }

    /// The yes is checked again when given: a turn that ended meanwhile is not interrupted,
    /// and a session that went, or a dropped link, sends nothing.
    @Test func theYesIsCheckedAgainWhenGiven() throws {
        let model = makeModel(open: Self.working)
        model.openInTerminal(sessionId: Self.working)
        let info = try #require(model.sessions.first { $0.id == Self.working })
        model.apply(.sessionUpdated(info.with(status: .idle, lastActivity: Fixtures.now)))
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
        offline.confirmOpenInTerminal()
        #expect(handoffs.count == 1)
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

    /// From a laptop the request is signed over exactly this session; a declined Touch ID
    /// sends nothing and says why.
    @Test func fromALaptopTheRequestCarriesAPresenceProof() async {
        let signer = FakePresenceSigner()
        let model = makeModel(signer: signer)
        model.openInTerminal(sessionId: Self.idle)
        #expect(await until { !handoffs.isEmpty })
        #expect(signer.signed == [.openInTerminal(sessionId: Self.idle)])
        guard case .openInTerminal(Self.idle, false, let proof?) = handoffs.first else {
            Issue.record("no proof")
            return
        }
        let message = PresenceStatement.openInTerminal(sessionId: Self.idle).message(signedAt: proof.signedAt)
        let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature)
        #expect(signature.map { signer.key.publicKey.isValidSignature($0, for: message) } == true)

        signer.declines = true
        let declined = makeModel(open: Self.working, signer: signer)
        declined.openInTerminal(sessionId: Self.working)
        declined.confirmOpenInTerminal()
        #expect(await until { declined.toast != nil })
        #expect(declined.toast?.message == AppModel.presenceRefusedMessage)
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
        #expect(model.focusComposer())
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
