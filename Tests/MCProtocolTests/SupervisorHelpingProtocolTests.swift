import Foundation
import Testing
@testable import MCProtocol

/// "Is it helping?" on the wire (assistant spec §11): one request, one answer of counts only.
@Suite struct SupervisorHelpingProtocolTests {
    static let report = HelpingReport(
        since: Date(timeIntervalSince1970: 0), until: Date(timeIntervalSince1970: 604_800),
        cards: [HelpingReport.Cards(kind: .startBrief, shown: 4, accepted: 3, dismissed: 1, left: 0)], feedShown: 2,
        feedPutAway: 1, stepsDone: 3, reviewLatency: 1_200, reviewsCounted: 2, turns: 9, dollars: 1.5, underused: [.retireNote])

    @Test func theRequestNeedsTheFeatureAndTheAnswerRoundTrips() throws {
        #expect(ClientMessage.supervisorHelping.requiredFeature == .supervisorHelping)
        #expect(!ClientMessage.supervisorHelping.isServed(by: [.supervisorAssistant, .grants]))
        #expect(ClientMessage.supervisorHelping.isServed(by: HostFeature.current))
        let line = try LineCodec.encode(ServerMessage.supervisorHelping(Self.report))
        #expect(try LineCodec.decode(ServerMessage.self, from: line) == .supervisorHelping(Self.report))
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(ClientMessage.supervisorHelping)) == .supervisorHelping)
    }

    @Test func acceptanceIsAcceptedOverShown() {
        #expect(Self.report.cards[0].acceptance == 0.75)
        #expect(HelpingReport.Cards(kind: .saveNote, shown: 0, accepted: 0, dismissed: 0, left: 0).acceptance == nil)
    }

    @Test func aCardKindIsTheActionsCaseAndAnUnknownOneReadsUnknown() throws {
        let brief = SessionBrief(title: "S", prompt: "p", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .plan,
                                 isolation: .worktree, stepId: nil)!
        let draft = PlanDraft(goalId: nil, goalTitle: "G", projectPath: nil, steps: [], baseRevision: nil)
        let grant = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: "/p", durationSeconds: 60))
        let pairs: [(ThreadAction, CardKind)] = [
            (.savePlan(draft), .savePlan), (.startBrief(brief), .startBrief), (.startBriefs([brief, brief]), .startBriefs),
            (.saveNote(projectPath: "/p", text: "n"), .saveNote), (.retireNote(noteId: UUID(), reason: "r", replacement: nil), .retireNote),
            (.giveGrant(grant), .giveGrant), (.replyToSession(sessionId: "s", text: "t"), .replyToSession),
            (.sessionControl(sessionId: "s", control: .interrupt, reason: "r"), .sessionControl),
            (.gitAction(target: .project(path: "/p"), action: .push), .unknown), (.unknown, .unknown),
        ]
        for (action, kind) in pairs { #expect(CardKind(action) == kind) }
        #expect(try JSONDecoder().decode([CardKind].self, from: Data(#"["retireNote","fromTheFuture"]"#.utf8)) == [.retireNote, .unknown])
    }
}
