import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Spec §8a.3: every hint is drawn from the table the router reads.
struct ShortcutCatalogTests {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000041")!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let session = Fixtures.sessions[0]

    func sampleFocus(_ scope: Shortcut.Scope) -> FocusTarget {
        switch scope {
        case .anywhere, .list: .sidebar
        case .session, .composer: .composer(sessionId: "a")
        case .approvalCard: .approval(id)
        case .transient: .transient(.rewind)
        }
    }

    /// Where `shortcut` works: Jump to latest is the conversation's alone among the lists.
    func sampleFocus(_ shortcut: Shortcut) -> FocusTarget {
        shortcut.intent == .jumpToLatest ? .conversation(sessionId: "a") : sampleFocus(shortcut.scope)
    }

    /// The context in which `shortcut`'s key does what its row says.
    func enabling(_ shortcut: Shortcut) -> KeyContext {
        KeyContext(
            turnRunning: shortcut.intent == .interrupt, completionOpen: shortcut.intent == .acceptCompletion,
            pendingApproval: id, offersSessionScope: true, canCancel: shortcut.intent == .cancel)
    }

    @Test func noTwoShortcutsShareKeysInOneScope() {
        #expect(ShortcutCatalog.collisions.isEmpty)
        #expect(Set(ShortcutCatalog.all.map(\.id)).count == ShortcutCatalog.all.count)
    }

    @Test func everyHintNamesARoutableKey() {
        for shortcut in ShortcutCatalog.all {
            // The press before the last one of a double press did nothing, just now.
            let lastEscape = shortcut.taps > 1 ? now - 0.1 : nil
            let routed = KeyRouter.intent(
                for: shortcut.keys, focus: sampleFocus(shortcut), context: enabling(shortcut),
                lastEscapeAt: lastEscape, now: now)
            #expect(routed == shortcut.intent, "\(shortcut.id)")
        }
    }

    @Test func everyActionHasAKey() {
        #expect(Set(KeyIntent.userActions).subtracting(ShortcutCatalog.all.map(\.intent)).isEmpty)
        // And no row asks for something that is not an action.
        #expect(Set(ShortcutCatalog.all.map(\.intent)).subtracting(KeyIntent.userActions).isEmpty)
    }

    @Test func hintsComeFromTheTable() {
        #expect(ShortcutCatalog.hint(for: .approvalAllow) == "Y")
        #expect(ShortcutCatalog.hint(for: .approvalDeny) == "N")
        #expect(ShortcutCatalog.hint(for: .approvalAllowForSession) == "A")
        #expect(ShortcutCatalog.hint(for: .jumpToApproval) == "⌘↩")
        #expect(ShortcutCatalog.hint(for: .openRewind) == "esc esc")
        #expect(ShortcutCatalog.hint(for: .cancel) == "esc")
        #expect(ShortcutCatalog.hint(for: .session(40)) == nil)
    }

    @Test func theComposerListsItsKeysAndNoListKeys() {
        let active = ShortcutCatalog.active(for: .composer(sessionId: "a"), session: session)
        let scopes = Set(active.map(\.scope))
        #expect(scopes == [.anywhere, .session, .composer])
        #expect(!active.contains { $0.intent == .approvalAllow })
        #expect(active.contains { $0.intent == .cycleMode })
    }

    @Test func aFocusedCardListsItsKeys() {
        let active = ShortcutCatalog.active(for: .approval(id), session: session)
        #expect(active.contains { $0.intent == .approvalAllow })
        #expect(active.contains { $0.intent == .moveNext })
        #expect(!active.contains { $0.intent == .cycleMode })
    }

    @Test func theConversationListsTheListKeysAndWhatEscapeDoes() {
        let active = ShortcutCatalog.active(for: .conversation(sessionId: "a"), session: session)
        #expect(active.filter { $0.scope == .composer }.map(\.intent) == [.interrupt, .openRewind])
        #expect(active.contains { $0.intent == .moveNext })
    }

    @Test func withNoSessionTheSessionKeysAreNotListed() {
        let active = ShortcutCatalog.active(for: .sidebar, session: nil)
        #expect(Set(active.map(\.scope)) == [.anywhere, .list])
    }

    @Test func aTransientListsCloseAndRewindItsOwnKeys() {
        let palette = ShortcutCatalog.active(for: .transient(.palette), session: session)
        #expect(palette.filter { $0.scope == .transient }.map(\.intent) == [.cancel])
        let rewind = ShortcutCatalog.active(for: .transient(.rewind), session: session)
        #expect(rewind.filter { $0.scope == .transient }.map(\.intent) == [.cancel, .movePrevious, .moveNext, .confirm])
        let completion = ShortcutCatalog.active(for: .transient(.completion), session: session)
        #expect(completion.contains { $0.intent == .acceptCompletion })
        #expect(ShortcutCatalog.active(for: .terminal(sessionId: "a"), session: session).allSatisfy {
            $0.scope == .anywhere || $0.scope == .session
        })
    }

    /// Everything listed as active is routed with that focus (given the row's condition).
    @Test func whatIsListedAsActiveWorks() {
        let focuses: [FocusTarget] = [
            .composer(sessionId: "a"), .conversation(sessionId: "a"), .approval(id), .sidebar, .terminal(sessionId: "a"),
            .transient(.palette), .transient(.rewind),
        ]
        for focus in focuses {
            for shortcut in ShortcutCatalog.active(for: focus, session: session) {
                let routed = KeyRouter.intent(
                    for: shortcut.keys, focus: focus, context: enabling(shortcut),
                    lastEscapeAt: shortcut.taps > 1 ? now - 0.1 : nil, now: now)
                #expect(routed == shortcut.intent, "\(shortcut.id) with focus \(focus)")
            }
        }
    }

    @MainActor @Test func theInboxLegendNamesTheCatalogsKeys() {
        #expect(KeyLegend.entries.map(\.keys) == ["j k", "y", "n", "r"])
        #expect(KeyLegend.entries.map(\.label) == ["move", "approve", "deny", "reply"])
    }

    // MARK: Overlay

    @Test func theOverlayListsExactlyTheActiveShortcutsGroupedByScope() {
        let active = ShortcutCatalog.active(for: .approval(id), session: session)
        let groups = ShortcutGroup.groups(of: active)
        #expect(groups.map(\.title) == ["Anywhere", "Session", "Lists", "Approval card"])
        // One row per shortcut, in the table's order; ⌥⌘1…9 share the first one's row.
        let listed = active.filter { shortcut in
            if case .session(let index) = shortcut.intent { index == 0 } else { true }
        }
        #expect(groups.flatMap(\.rows).map(\.id) == Shortcut.Scope.allCases.flatMap { scope in
            listed.filter { $0.scope == scope }.map(\.id)
        })
        let sessions = groups[0].rows.first { $0.id == "session-1" }
        #expect(sessions?.keys == "⌥⌘1…9")
        #expect(sessions?.title == "Session 1 to 9")
        #expect(ShortcutOverlay.columns(groups).map { $0.map(\.title) } == [["Anywhere"], ["Session", "Lists", "Approval card"]])
        #expect(ShortcutOverlay.columns([]).isEmpty)
    }

    @Test func theComposersGroupAlsoSaysWhatTypingDoes() {
        let groups = ShortcutGroup.groups(of: ShortcutCatalog.active(for: .composer(sessionId: "a"), session: session))
        let composer = groups.first { $0.title == "Composer" }
        #expect(composer?.rows.prefix(ShortcutCatalog.typing.count).map(\.keys) == ShortcutCatalog.typing.map(\.keys))
        #expect(composer?.rows.contains { $0.keys == "⇧⇥" } == true)
        #expect(ShortcutGroup.groups(of: []).isEmpty)
        #expect(Shortcut.Scope.allCases.map(ShortcutGroup.title(for:)).count == Set(Shortcut.Scope.allCases.map(ShortcutGroup.title(for:))).count)
    }
}
