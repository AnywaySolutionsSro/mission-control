import Foundation
import Testing
@testable import MCProtocol

/// The suggestions feed on the wire (spec §17.3, §17.4): the client's actions, the feed and
/// an update's progress, and the presence statements of the two actions that run something.
@Suite struct SuggestionMessageTests {
    static let item = Suggestion(
        id: "brewFormula:ripgrep", kind: .brewFormula, subject: "ripgrep", projectPath: nil, title: "Update ripgrep",
        detail: "14.1.0 → 14.1.1 (Homebrew)", urgency: .info, facts: "14.1.0->14.1.1",
        action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"]),
        firstSeen: Date(timeIntervalSince1970: 1_800_000_000))

    @Test func everyClientMessageRoundTrips() throws {
        let proof = PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data([1, 2, 3]))
        let messages: [ClientMessage] = [
            .openSuggestions, .closeSuggestions, .dismissSuggestion(id: "brewFormula:ripgrep"),
            .snoozeSuggestion(id: "npmGlobal:typescript", days: 7), .muteSuggestions(kind: .pipUser, subject: nil, muted: true),
            .muteSuggestions(kind: .idea, subject: "/Users/me/code/app", muted: false),
            .runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1"),
            .runSuggestedUpdate(id: "brewFormula:ripgrep", facts: "14.1.0->14.1.1", proof: proof),
            .openSoftwareUpdate(), .openSoftwareUpdate(proof: proof),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
    }

    @Test func theFeedAndEveryUpdateStateRoundTrip() throws {
        let states: [UpdateState] = [.running, .succeeded, .failed(status: 1), .failed(status: 124), .refused("another update is running")]
        var messages: [ServerMessage] = states.map { .updateProgress(id: "brewFormula:ripgrep", state: $0, logTail: "==> Pouring\nok") }
        messages.append(.suggestions(
            items: [Self.item], more: 3,
            mutes: [SuggestionMute(kind: .brewFormula, subject: "ripgrep"), SuggestionMute(kind: .pipUser, subject: nil)]))
        messages.append(.suggestions(items: [], more: 0, mutes: []))
        for message in messages {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
        }
    }

    @Test func aMuteOfAKindThisVersionDoesNotKnowReadsAsUnknown() throws {
        let json = #"{"kind":"cargoGlobal","subject":"ripgrep"}"#
        #expect(try JSONDecoder().decode(SuggestionMute.self, from: Data(json.utf8)) == SuggestionMute(kind: .unknown, subject: "ripgrep"))
    }

    @Test func aProofForOneUpdateOrVersionNeverFitsAnotherOrSoftwareUpdate() {
        let at = Date(timeIntervalSince1970: 1_800_000_000.7)
        let ripgrep = PresenceStatement.runUpdate(suggestionId: "brewFormula:ripgrep", facts: "14.1.0->14.1.1").message(signedAt: at)
        let newer = PresenceStatement.runUpdate(suggestionId: "brewFormula:ripgrep", facts: "14.1.0->14.1.2").message(signedAt: at)
        let jq = PresenceStatement.runUpdate(suggestionId: "brewFormula:jq", facts: "14.1.0->14.1.1").message(signedAt: at)
        let pane = PresenceStatement.openSoftwareUpdate.message(signedAt: at)
        #expect(Set([ripgrep, newer, jq, pane]).count == 4)
        #expect(String(decoding: pane, as: UTF8.self) == "mc-presence-1|software-update|1800000000")
        let hash = PresenceStatement.hash("brewFormula:ripgrep")
        let facts = PresenceStatement.hash("14.1.0->14.1.1")
        #expect(String(decoding: ripgrep, as: UTF8.self) == "mc-presence-1|update|\(hash)|\(facts)|1800000000")
    }
}
