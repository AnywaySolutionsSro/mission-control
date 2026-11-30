import Foundation
import Testing
@testable import MCProtocol

/// The wire of standing grants (assistant spec §7): the messages, the presence statement, and
/// what a client is shown.
@Suite struct GrantMessagesTests {
    static let path = "/projects/example"
    static let draft = GrantDraft(scope: .startSessions(max: 2, modes: [.plan], worktreeOnly: true), projectPath: path, durationSeconds: 3_600)!
    static let grant = SupervisorGrant(
        id: UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!, scope: .controlOwnSessions, projectPath: path, goalId: nil,
        createdAt: Date(timeIntervalSince1970: 1_000), expiresAt: Date(timeIntervalSince1970: 4_600), uses: 0, revokedAt: nil)!

    @Test func theMessagesRoundTripAndNeedTheGrantsFeature() throws {
        let messages: [ClientMessage] = [
            .openGrants, .giveGrant(draft: Self.draft), .revokeGrants(id: nil), .revokeGrants(id: Self.grant.id, interruptSessions: true),
            .auditEntries, .sendProposedReply(messageId: Self.grant.id, projectPath: Self.path, text: "Carry on"),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
            #expect(message.requiredFeature == .grants)
            #expect(!message.isServed(by: [.supervisorAssistant, .assistantEdits]) && message.isServed(by: [.grants]))
        }
        #expect(ClientMessage.giveGrant(draft: Self.draft).requestName == RequestName.giveGrant)
        let activity = GrantActivity(kind: .used, at: Date(timeIntervalSince1970: 2_000), grant: Self.grant, proposalId: UUID())
        for reply in [ServerMessage.grants(GrantsState(enabled: true, live: [Self.grant], sessions: ["s-1"])), .auditEntries([activity])] {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(reply)) == reply)
        }
    }

    @Test func aProofOfOneDraftNeverGivesAnother() {
        let statement = PresenceStatement.giveGrant(Self.draft)
        let others = [
            GrantDraft(scope: .startSessions(max: 3, modes: [.plan], worktreeOnly: true), projectPath: Self.path, durationSeconds: 3_600)!,
            GrantDraft(scope: .startSessions(max: 2, modes: [.plan, .rules], worktreeOnly: true), projectPath: Self.path, durationSeconds: 3_600)!,
            GrantDraft(scope: .startSessions(max: 2, modes: [.plan], worktreeOnly: false), projectPath: Self.path, durationSeconds: 3_600)!,
            GrantDraft(scope: .startSessions(max: 2, modes: [.plan], worktreeOnly: true), projectPath: "/projects/other", durationSeconds: 3_600)!,
            GrantDraft(scope: .startSessions(max: 2, modes: [.plan], worktreeOnly: true), projectPath: Self.path, goalId: UUID(),
                       durationSeconds: 3_600)!,
            GrantDraft(scope: .startSessions(max: 2, modes: [.plan], worktreeOnly: true), projectPath: Self.path, durationSeconds: 7_200)!,
        ]
        let at = Date(timeIntervalSince1970: 1_000)
        for other in others {
            #expect(PresenceStatement.giveGrant(other).message(signedAt: at) != statement.message(signedAt: at))
        }
        #expect(PresenceStatement.giveGrant(Self.draft) == statement)
        #expect(String(decoding: statement.message(signedAt: at), as: UTF8.self).hasPrefix("mc-presence-1|grant-give|"))
    }

    @Test func whatAClientIsShownIsBounded() throws {
        let many = (0..<600).map { "s-\($0)" }
        let state = GrantsState(enabled: true, live: Array(repeating: Self.grant, count: 600), sessions: many)
        #expect(state.live.count == GrantsState.maxListed && state.sessions.count == GrantsState.maxListed)
        // A longer list from the wire is cut the same way.
        let json = #"{"enabled":false,"live":[],"sessions":"# + "[" + many.map { "\"\($0)\"" }.joined(separator: ",") + "]}"
        let decoded = try JSONDecoder().decode(GrantsState.self, from: Data(json.utf8))
        #expect(decoded.sessions.count == GrantsState.maxListed && !decoded.enabled)
        #expect(GrantsState.off == GrantsState(enabled: false, live: [], sessions: []))
        // An activity of a kind this version does not know is shown neutrally.
        let row = try JSONEncoder().encode(GrantActivity(kind: .given, at: Date(timeIntervalSince1970: 0), grant: Self.grant, proposalId: nil))
        let renamed = String(decoding: row, as: UTF8.self).replacingOccurrences(of: "\"given\"", with: "\"paused\"")
        #expect(try JSONDecoder().decode(GrantActivity.self, from: Data(renamed.utf8)).kind == .unknown)
        // So is an outcome of a kind it does not know; a known one reads as it is.
        let used = try JSONEncoder().encode(GrantActivity(
            kind: .used, at: Date(timeIntervalSince1970: 0), grant: Self.grant, proposalId: nil, outcome: .compacted))
        #expect(try JSONDecoder().decode(GrantActivity.self, from: used).outcome == .compacted)
        let newer = String(decoding: used, as: UTF8.self).replacingOccurrences(of: "\"compacted\"", with: "\"rewound\"")
        #expect(try JSONDecoder().decode(GrantActivity.self, from: Data(newer.utf8)).outcome == .unknown)
    }

    @Test func eachScopeHasItsKindAndAProjectOneLiveGrantOfEach() {
        #expect(SupervisorGrant.Scope.startSessions(max: 1, modes: [.plan], worktreeOnly: true).kind == .startSessions)
        #expect(SupervisorGrant.Scope.messageOwnSessions(maxPerHour: 1).kind == .messageOwnSessions)
        #expect(SupervisorGrant.Scope.controlOwnSessions.kind == .controlOwnSessions)
        #expect(SupervisorGrant.Limits.livePerKind == 1)
    }
}
