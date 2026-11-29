import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum HookTestFixtures {
    static let command = "node ~/.codex/hooks/a.js"
    static let source = "~/.codex/hooks.json"
    static let sample =
        #"{"cwd":"/tmp","hook_event_name":"PostToolUse","session_id":"00000000-0000-4000-8000-000000000000","tool_input":{"command":"ls"},"tool_name":"Bash","tool_response":{"stdout":"README.md"},"turn_id":"turn-0"}"#
    /// A sample longer than a collapsed card shows.
    static let longSample = #"{"a":""# + String(repeating: "x ", count: 400) + #""}"#

    static func action(sample: String = sample, command: String = command, projectFile: Bool = false) -> ThreadAction {
        .hookTest(agent: .codex, event: "PostToolUse", command: command, source: source, sample: sample, projectFile: projectFile)
    }

    /// A command as the host stores it with a secret redacted, on two lines.
    static let redacted = "API_TOKEN=‹redacted›\nnode ~/.codex/hooks/a.js"

    static func message(_ n: Int, _ action: ThreadAction, started: ProposalStart? = nil) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(500 + n), projectPath: ThreadMessage.globalThread, role: .supervisor,
            body: "Here is a test of that hook. It runs on the Studio only if you run it.", at: Fixtures.ago(60), ideaId: nil,
            action: action, started: started)
    }
}

/// S17: the doctor's hook test card in the supervisor panel. The click sends only the
/// message's id, signed from a Mac with a key, once.
@MainActor
struct HookTestCardTests {
    typealias F = HookTestFixtures
    let sent = SentMessages()

    init() {
        _ = CardLayoutStore.measureForTests()
    }

    func panel(_ messages: [ThreadMessage], signer: FakePresenceSigner? = nil) -> AppModel {
        let sent = sent
        let model = Models.supervisorPanel(thread: messages) { $0.presenceSigner = signer }
        model.onSend = { sent.record($0) }
        return model
    }

    func proposal(_ model: AppModel, _ n: Int) throws -> HookTestProposalModel {
        try #require(model.supervisorPanel.thread.first { $0.id == Fixtures.id(500 + n) }?.actions.hookTest)
    }

    var runs: [ClientMessage] {
        sent.all.filter { if case .runHookTest = $0 { true } else { false } }
    }

    @Test func theModelKeepsTheHostsValuesWhole() throws {
        let model = try #require(HookTestProposalModel(F.action(), ran: false))
        #expect(model.agent == .codex && model.event == "PostToolUse" && model.command == F.command)
        #expect(model.source == F.source && model.sample == F.sample && model.intact && !model.ran)
        // What sanitizing would change is shown cleaned and never runs.
        let hidden = try #require(HookTestProposalModel(F.action(command: "echo ok\u{202E} #"), ran: false))
        #expect(!hidden.intact && !hidden.command.unicodeScalars.contains("\u{202E}"))
        let control = try #require(HookTestProposalModel(F.action(sample: "{\"a\":\"\u{1B}[31m\"}"), ran: false))
        #expect(!control.intact)
        // An unknown agent, an unclean event or source: no card.
        #expect(HookTestProposalModel(.hookTest(agent: .unknown, event: "Stop", command: "c", source: "s", sample: "{}"), ran: false) == nil)
        #expect(HookTestProposalModel(.hookTest(agent: .codex, event: "", command: "c", source: "s", sample: "{}"), ran: false) == nil)
        #expect(HookTestProposalModel(.hookTest(agent: .codex, event: "Stop", command: "c", source: "~/a\u{1B}", sample: "{}"), ran: false) == nil)
        #expect(HookTestProposalModel(.unknown, ran: false) == nil)
        #expect(ActionProposals(F.action(), projectPath: ThreadMessage.globalThread).hookTest != nil)
        // The redaction marker and a second line are shown as they are, and can run.
        let redacted = try #require(HookTestProposalModel(F.action(command: F.redacted, projectFile: true), ran: false))
        #expect(redacted.intact && redacted.command == F.redacted && redacted.projectFile)
        #expect(HookTestProposalModel(F.action(command: ""), ran: false)?.intact == false)
        #expect(ActionProposals(F.action(), projectPath: ThreadMessage.globalThread, started: true).hookTest?.ran == true)
    }

    @Test func onlyThePanelShowsIt() {
        let proposals = ActionProposals(F.action(), projectPath: ThreadMessage.globalThread)
        #expect(ThreadActionCards.kinds(proposals, surface: .panel) == [.hookTest])
        #expect(ThreadActionCards.kinds(proposals, surface: .project).isEmpty)
    }

    @Test func theClickSendsOnlyTheMessageIdSigned() async throws {
        let signer = FakePresenceSigner()
        let model = panel([F.message(1, F.action())], signer: signer)
        let proposal = try proposal(model, 1)
        HookTestCard(model: model, messageId: Fixtures.id(501), proposal: proposal).run()
        #expect(await eventually { runs.count == 1 })
        guard case .runHookTest(let id, let proof)? = runs.first else { Issue.record("should send"); return }
        #expect(id == Fixtures.id(501) && proof != nil)
        // The proof signs what the card showed.
        #expect(signer.signed == [.hookTest(
            messageId: Fixtures.id(501), agent: .codex, event: "PostToolUse", source: F.source, command: F.command, sample: F.sample,
            projectFile: false)])
        #expect(signer.signed == [proposal.statement(messageId: id)])
        // It waits for the host: only the host's `started` says it ran.
        #expect(model.isRunningHookTest(id) && !proposal.ran)
        #expect(!model.canRunHookTest(messageId: id, proposal: proposal))
    }

    @Test func aSecondClickRunsNothing() throws {
        let model = panel([F.message(1, F.action())])
        let proposal = try proposal(model, 1)
        model.runHookTest(messageId: Fixtures.id(501), proposal: proposal)
        model.runHookTest(messageId: Fixtures.id(501), proposal: proposal)
        #expect(runs == [.runHookTest(messageId: Fixtures.id(501))])
        // One the host already ran sends nothing either.
        let ran = panel([F.message(2, F.action(), started: ProposalStart(sessionId: "", at: Fixtures.now))])
        ran.runHookTest(messageId: Fixtures.id(502), proposal: try self.proposal(ran, 2))
        #expect(runs.count == 1)
    }

    @Test func aDeclinedTouchIDSendsNothingAndTheCardStays() async throws {
        let signer = FakePresenceSigner()
        signer.declines = true
        let model = panel([F.message(1, F.action())], signer: signer)
        let proposal = try proposal(model, 1)
        model.runHookTest(messageId: Fixtures.id(501), proposal: proposal)
        #expect(await eventually { signer.signed.count == 1 })
        #expect(runs.isEmpty)
        #expect(!model.isRunningHookTest(Fixtures.id(501)))
    }

    @Test func aRefusalLetsTheCardRunAgainAndTheHostsMarkSaysItRan() throws {
        let model = panel([F.message(1, F.action())])
        let proposal = try proposal(model, 1)
        model.runHookTest(messageId: Fixtures.id(501), proposal: proposal)
        #expect(model.isRunningHookTest(Fixtures.id(501)))
        let subject = ClientMessage.runHookTest(messageId: Fixtures.id(501)).errorSubject
        #expect(subject.request == RequestName.runHookTest && subject.itemId == Fixtures.id(501).uuidString)
        model.apply(.failure(HostError(.failed, message: "the hook changed since this was proposed", subject: subject)))
        #expect(!model.isRunningHookTest(Fixtures.id(501)))
        #expect(model.canRunHookTest(messageId: Fixtures.id(501), proposal: proposal))
        // An older host's error names nothing: every waiting test is freed.
        model.runHookTest(messageId: Fixtures.id(501), proposal: proposal)
        model.apply(.error("this test already ran"))
        #expect(!model.isRunningHookTest(Fixtures.id(501)))
        // The host sends the message again with `started`: it keeps its place and reads as run.
        let before = model.supervisorPanel.thread.map(\.id)
        model.apply(.threadMessage(F.message(1, F.action(), started: ProposalStart(sessionId: "", at: Fixtures.now))))
        #expect(model.supervisorPanel.thread.map(\.id) == before)
        #expect(try self.proposal(model, 1).ran)
    }

    @Test func nothingRunsOfflineOrForAnAlteredText() throws {
        let model = panel([F.message(1, F.action()), F.message(2, F.action(command: "echo\u{202E}"))])
        model.runHookTest(messageId: Fixtures.id(502), proposal: try proposal(model, 2))
        model.apply(.reconnecting(attempt: 1))
        model.runHookTest(messageId: Fixtures.id(501), proposal: try proposal(model, 1))
        #expect(runs.isEmpty)
    }

    @Test func theButtonWaitsUntilALongSampleWasOpened() throws {
        let model = panel([F.message(1, F.action(sample: F.longSample)), F.message(2, F.action())])
        let long = try proposal(model, 1)
        let command = FullTextGate.opened(long.command, openedText: nil, intact: true)
        var sample = FullTextGate.opened(long.sample, openedText: nil, intact: true)
        #expect(sample.needsExpanding)
        #expect(!HookTestCard.isRunnable(model: model, messageId: Fixtures.id(501), proposal: long, command: command, sample: sample))
        sample.expand()
        #expect(HookTestCard.isRunnable(model: model, messageId: Fixtures.id(501), proposal: long, command: command, sample: sample))
        let short = try proposal(model, 2)
        let shortSample = FullTextGate.opened(short.sample, openedText: nil, intact: true)
        #expect(HookTestCard.isRunnable(
            model: model, messageId: Fixtures.id(502), proposal: short,
            command: FullTextGate.opened(short.command, openedText: nil, intact: true), sample: shortSample))
        #expect(HookTestCard.headline(short) == "Codex · PostToolUse")
        #expect(HookTestCard.headline(try #require(HookTestProposalModel(
            .hookTest(agent: .claude, event: "Stop", command: "c", source: "s", sample: "{}"), ran: false))) == "Claude Code · Stop")
    }
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct HookTestCardSnapshotTests {
    typealias F = HookTestFixtures

    @Test func theCardShowsCommandSourceWholeSampleFolderTimeoutAndTheNotASandboxLine() throws {
        _ = CardLayoutStore.measureForTests()
        let messages = [
            F.message(1, F.action()),
            F.message(2, F.action(sample: F.longSample)),
            F.message(3, F.action(), started: ProposalStart(sessionId: "", at: Fixtures.now)),
            F.message(4, F.action(command: F.redacted, projectFile: true)),
        ]
        let model = Models.supervisorPanel(thread: messages)
        // The last one was sent and waits for the host.
        model.supervisorPanel.hookTestsRunning.insert(Fixtures.id(504))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                ForEach(model.supervisorPanel.thread) { message in
                    ThreadActionCards(model: model, messageId: message.id, proposals: message.actions, surface: .panel)
                }
            }
            .frame(width: 420)
        }
        assertAppearances(of: view, size: CGSize(width: 480, height: 2_080), named: "hook-test-cards")
    }
}
