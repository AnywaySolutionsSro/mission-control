import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// End and ⌘↓ jump to the latest message with the conversation focused, and nowhere else:
/// in the composer they keep moving the caret (spec §8a.3, §8a.5).
@MainActor
struct JumpToLatestKeyTests {
    static let id = "s-9b10"
    static let end = KeyInput.end
    static let commandDown = KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .command)

    func intent(_ key: KeyInput, focus: FocusTarget) -> KeyIntent? {
        KeyRouter.intent(for: key, focus: focus, context: KeyContext(), lastEscapeAt: nil, now: Fixtures.now)
    }

    @Test func onlyTheConversationTakesTheKeys() {
        for key in [Self.end, Self.commandDown] {
            #expect(intent(key, focus: .conversation(sessionId: Self.id)) == .jumpToLatest)
            #expect(intent(key, focus: .composer(sessionId: Self.id)) == nil)
            #expect(intent(key, focus: .sidebar) == nil)
            #expect(intent(key, focus: .approval(UUID())) == nil)
            #expect(intent(key, focus: .transient(.completion)) == nil)
            #expect(intent(key, focus: .terminal(sessionId: Self.id)) == nil)
        }
        // A plain ↓ on the conversation still moves the cursor.
        #expect(intent(.down, focus: .conversation(sessionId: Self.id)) == .moveNext)
    }

    @Test func theOverlayListsThemOnlyOnTheConversation() {
        let session = Fixtures.sessions.first { $0.id == Self.id }
        let ids = { (focus: FocusTarget) in Set(ShortcutCatalog.active(for: focus, session: session).map(\.id)) }
        let rows: Set<String> = ["jump-to-latest", "jump-to-latest-command"]
        #expect(rows.isSubset(of: ids(.conversation(sessionId: Self.id))))
        #expect(ids(.composer(sessionId: Self.id)).isDisjoint(with: rows))
        #expect(ids(.sidebar).isDisjoint(with: rows))
        #expect(ShortcutCatalog.hint(for: .jumpToLatest) == "End")
        #expect(Self.commandDown.display == "⌘↓")
        #expect(ShortcutCatalog.collisions.isEmpty)
        #expect(!Self.end.isPrintable)
    }

    func model() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: Self.id)
        model.apply(.timeline(sessionId: Self.id, items: TimelineFixtures.short, reset: true))
        return model
    }

    @Test func endOnTheConversationFollowsAgain() throws {
        let model = model()
        let store = try #require(model.selectedTimeline)
        model.conversationScrolled(nearBottom: false, in: Self.id)
        model.isComposerFocused = false
        model.moveFocus(to: .conversation(sessionId: Self.id))
        #expect(model.handle(Self.end))
        #expect(store.follower.isFollowing)
        model.conversationScrolled(nearBottom: false, in: Self.id)
        #expect(model.handle(Self.commandDown))
        #expect(store.follower.isFollowing)
        #expect(model.focus.current == .conversation(sessionId: Self.id))
    }

    @Test func theComposerKeepsEndAndCommandDown() throws {
        let model = model()
        let store = try #require(model.selectedTimeline)
        model.conversationScrolled(nearBottom: false, in: Self.id)
        model.moveFocus(to: .composer(sessionId: Self.id))
        #expect(!model.handle(Self.end))
        #expect(!model.handle(Self.commandDown))
        #expect(!store.follower.isFollowing)
        #expect(!model.jumpToLatestByKey())
    }

    @Test func aKeyRearmScrollsButAUsersOwnScrollDoesNot() {
        #expect(TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .idle, distanceFromBottom: 600))
        #expect(!TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .interacting, distanceFromBottom: 600))
        #expect(!TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .decelerating, distanceFromBottom: 600))
        #expect(!TailFollowLogic.scrollsOnRearm(isFollowing: false, phase: .idle, distanceFromBottom: 600))
    }

    /// Within the follow line the list is already where following wants it: no snap.
    @Test func noSnapOnRearmWithinFortyPoints() {
        #expect(!TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .idle, distanceFromBottom: 40))
        #expect(!TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .idle, distanceFromBottom: 12))
        #expect(TailFollowLogic.scrollsOnRearm(isFollowing: true, phase: .idle, distanceFromBottom: 41))
    }

    @Test func bannersKeepTheirIdentityAcrossUpdates() {
        let all: [SessionBanner] = [
            .untrustedFolder, .mcpNeedsAuth(["a"]), .loginRequired(.claude), .interrupted,
            .unsupportedVersion("9.9"), .usageLimit(resetsAt: nil),
        ]
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(SessionBanner.mcpNeedsAuth(["a"]).id == SessionBanner.mcpNeedsAuth(["b", "c"]).id)
        #expect(SessionBanner.usageLimit(resetsAt: nil).id == SessionBanner.usageLimit(resetsAt: Fixtures.now).id)
    }
}
