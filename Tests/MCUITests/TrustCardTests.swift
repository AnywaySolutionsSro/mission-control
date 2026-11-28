import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// R1 H4-1 and V1 M5 in the client: an agent's trust question is a "Needs you" card, and
/// only its own button ever tells the host to trust a folder.
@MainActor
@Suite(.snapshots(record: .missing))
struct TrustCardTests {
    static func session(_ id: String, agent: AgentKind, _ prompt: TrustPrompt?, project: String = "untrusted-repo") -> SessionInfo {
        SessionInfo(
            id: id, name: "\(project)-\(id)", projectPath: "/Users/me/code/" + project, status: .working,
            lastActivity: Fixtures.ago(45), task: nil, agent: agent,
            // The host flags the terminal while a question waits, and for Codex before its first hook.
            needsTerminal: agent == .codex || prompt != nil ? true : nil, trustPrompt: prompt)
    }

    static let asking = [
        session("c1", agent: .claude, .folder),
        session("x1", agent: .codex, .folder, project: "codex-repo"),
        session("x2", agent: .codex, .hooks, project: "codex-hooks"),
    ]

    func model(_ sessions: [SessionInfo] = asking) -> (AppModel, SentMessages) {
        let model = AttentionFixtures.model(sessions: sessions, pending: [])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        return (model, sent)
    }

    /// The trust answers among everything the model sent (opening a session sends more).
    func trusts(_ sent: SentMessages) -> [ClientMessage] {
        sent.all.filter { if case .answerTrustPrompt = $0 { true } else { false } }
    }

    func item(_ model: AppModel, _ sessionId: String) throws -> AttentionItem {
        try #require(model.attention.items.first { $0.sessionId == sessionId })
    }

    @Test func aTrustQuestionIsACardThatSaysWhatIsAskedAndWhere() throws {
        let (model, _) = model()
        let claude = try item(model, "c1")
        #expect(claude.kind == .needsTerminal)
        #expect(claude.title == "Trust this folder?")
        #expect(claude.trust == TrustQuestion(prompt: .folder, answersHere: true))
        #expect(claude.action == .trustFolder)
        #expect(claude.action.title == "Trust Folder" && claude.action.symbol == "checkmark.shield")
        #expect(claude.reason == "Its own hooks and MCP servers run once trusted · /Users/me/code/untrusted-repo")
        // Codex's questions are never answered from here: the terminal is the only way.
        let folder = try item(model, "x1")
        #expect(folder.title == "Trust this folder?" && folder.trust?.answersHere == false && folder.action == .openTerminal)
        #expect(folder.reason == "Answer in the terminal: trusting is saved in your Codex settings · /Users/me/code/codex-repo")
        let hooks = try item(model, "x2")
        #expect(hooks.title == "Review new hooks" && hooks.action == .openTerminal)
        #expect(hooks.reason == "Answer in the terminal: Codex asks before it runs new hooks · /Users/me/code/codex-hooks")
        // Found by what it asks, and kept when marked seen.
        #expect(claude.searchKey.contains("trust this folder?") && hooks.searchKey.contains("review new hooks"))
        #expect(claude.seen(true).trust == claude.trust)
        // Without a question, a session is whatever it was.
        #expect(TrustQuestion(Self.session("n", agent: .claude, nil)) == nil)
        #expect(try item(self.model([Self.session("n", agent: .codex, nil)]).0, "n").title == "Needs the terminal")
    }

    /// A trust question waits on the user like any question: the project's sidebar row
    /// says so; a project whose sessions ask nothing does not.
    @Test func aTrustQuestionMarksItsProjectAsWaitingInTheSidebar() throws {
        let (model, _) = model(Self.asking + [Self.session("q1", agent: .claude, nil, project: "quiet-repo")])
        let waiting = Set(model.sidebarProjects.filter(\.isWaiting).map(\.name))
        #expect(waiting.isSuperset(of: ["untrusted-repo", "codex-repo", "codex-hooks"]))
        #expect(!waiting.contains("quiet-repo"))
    }

    @Test func onlyTheCardsOwnButtonTrustsAFolder() throws {
        let (model, sent) = model()
        let claude = try item(model, "c1")
        // A notification's click, a keyboard "open", opening the item: none of them trusts.
        model.openAttention(id: claude.id)
        model.openAttention(claude)
        #expect(trusts(sent).isEmpty)
        #expect(model.selection.sessionId == "c1")
        // The button does, once per click.
        AttentionCard(model: model, item: claude).open()
        #expect(trusts(sent) == [.answerTrustPrompt(sessionId: "c1", trust: true)])
        // A Codex card's button opens the session and its terminal; it trusts nothing.
        AttentionCard(model: model, item: try item(model, "x1")).open()
        #expect(model.selection.sessionId == "x1")
        model.trustFolder(of: try item(model, "x1"))
        model.trustFolder(of: try item(model, "x2"))
        #expect(trusts(sent).count == 1)
    }

    @Test func aStaleCardOrALostLinkTrustsNothing() throws {
        let (model, sent) = model()
        let claude = try item(model, "c1")
        // The question was answered meanwhile (in the terminal): the old card does nothing.
        model.apply(.event(seq: 2, .sessionUpdated(Self.session("c1", agent: .claude, nil))))
        model.trustFolder(of: claude)
        // Asked again, but the link is down: never queued for later.
        model.apply(.event(seq: 3, .sessionUpdated(Self.session("c1", agent: .claude, .folder))))
        model.apply(ConnectionState.reconnecting(attempt: 1))
        model.trustFolder(of: claude)
        // A session that is gone.
        model.apply(ConnectionState.connected)
        model.apply(.event(seq: 4, .sessionRemoved(id: "c1")))
        model.trustFolder(of: claude)
        #expect(trusts(sent).isEmpty)
        #expect(sent.all.isEmpty)
    }

    @Test func trustCards() throws {
        let (model, _) = model()
        let gallery = Canvas(alignment: .topLeading) {
            VStack(spacing: Metrics.sm) {
                ForEach(model.attention.items) { AttentionCard(model: model, item: $0) }
            }
        }
        assertAppearances(of: gallery, size: CGSize(width: 860, height: 250), named: "trust-cards")
    }
}

/// The trust question on the wire: optional, and read leniently.
struct TrustPromptProtocolTests {
    func json(_ session: SessionInfo) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
    }

    @Test func aSessionCarriesItsQuestionOnlyWhenItHasOne() throws {
        let plain = SessionInfo(id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil)
        #expect(try json(plain)["trustPrompt"] == nil)
        let asking = plain.with(trustPrompt: .hooks)
        #expect(try json(asking)["trustPrompt"] as? String == "hooks")
        #expect(try JSONDecoder().decode(SessionInfo.self, from: JSONEncoder().encode(asking)) == asking)
        // Every copy keeps it; only `with(trustPrompt:)` changes it.
        #expect(asking.with(status: .working, lastActivity: plain.lastActivity).trustPrompt == .hooks)
        #expect(asking.with(needsTerminal: true).trustPrompt == .hooks)
        #expect(asking.with(model: "m", contextUsedPercent: 1, costUSD: 2).trustPrompt == .hooks)
        #expect(asking.with(trustPrompt: nil) == plain)
    }

    @Test(arguments: [#""folder""#, #""hooks""#, #""something-newer""#, "7", "null", #"{"kind":"folder"}"#])
    func anUnknownOrMalformedQuestionReadsAsNone(_ value: String) throws {
        let line = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":1,"trustPrompt":\#(value)}"#
        let session = try JSONDecoder().decode(SessionInfo.self, from: Data(line.utf8))
        let expected: TrustPrompt? = value == #""folder""# ? .folder : value == #""hooks""# ? .hooks : nil
        #expect(session.trustPrompt == expected)
        #expect(session.id == "s" && session.status == .idle)
    }

    @Test func anOlderHostsSessionHasNone() throws {
        let line = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":1}"#
        #expect(try JSONDecoder().decode(SessionInfo.self, from: Data(line.utf8)).trustPrompt == nil)
    }

    @Test func theAnswerRoundTripsAndAnOlderHostSkipsIt() throws {
        let message = ClientMessage.answerTrustPrompt(sessionId: "s-1", trust: true)
        let line = try LineCodec.encode(message)
        #expect(String(decoding: line, as: UTF8.self) == #"{"answerTrustPrompt":{"sessionId":"s-1","trust":true}}"# + "\n")
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: line.dropLast()) == message)
    }
}
