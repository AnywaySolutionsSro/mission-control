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

    /// A focus in which `shortcut` works: for a transient's key, a transient that uses it (the
    /// Agents view for its own keys);
    /// for Jump to latest, the conversation (the only list it works on).
    func sampleFocus(_ shortcut: Shortcut) -> FocusTarget {
        switch shortcut.scope {
        case .list where shortcut.intent == .jumpToLatest: .conversation(sessionId: "a")
        case .anywhere, .list: .sidebar
        case .session, .composer: .composer(sessionId: "a")
        case .approvalCard: .approval(id)
        case .transient where shortcut.id.hasPrefix("agents-"): .transient(.agents)
        case .transient:
            shortcut.intent == .pagePrevious || shortcut.intent == .pageNext ? .transient(.shortcuts) : .transient(.rewind)
        // The Supervisor's keys are routed by `AssistantKeys`, the feed's by `SuggestionKey`
        // (both checked below), not by focus.
        case .thread, .proposalCard, .board, .briefSheet, .palette, .memory, .noteEditor, .suggestions, .mcpServers, .tableViewer: .sidebar
        }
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

    /// The check finds a clash: the same presses of one key in one scope. The same key in
    /// another scope, or pressed twice, is no clash.
    @Test func theCollisionCheckFindsAClash() {
        let rows = [
            Shortcut("first", .escape, "Close", .cancel, .composer),
            Shortcut("elsewhere", .escape, "Close", .cancel, .list),
            Shortcut("twice", .escape, "Rewind", .openRewind, .composer, taps: 2),
            Shortcut("second", .escape, "Leave", .cancel, .composer),
        ]
        #expect(ShortcutCatalog.collisions(in: rows) == [["first", "second"]])
    }

    @Test func everyHintNamesARoutableKey() {
        let assistant: Set<Shortcut.Scope> = [.thread, .proposalCard, .board, .briefSheet, .palette, .memory, .noteEditor, .mcpServers, .tableViewer]
        for shortcut in ShortcutCatalog.all where assistant.contains(shortcut.scope) {
            #expect(AssistantKeys.intent(for: shortcut.keys, in: shortcut.scope) == shortcut.intent, "\(shortcut.id)")
        }
        // The feed reads its own keys; Escape is its view's too.
        for shortcut in ShortcutCatalog.all where shortcut.scope == .suggestions {
            #expect(SuggestionKey(shortcut.keys)?.intent ?? (shortcut.keys == .escape ? .cancel : nil) == shortcut.intent, "\(shortcut.id)")
        }
        for shortcut in ShortcutCatalog.all where !assistant.contains(shortcut.scope) && shortcut.scope != .suggestions {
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
        let overlay = ShortcutCatalog.active(for: .transient(.shortcuts), session: session)
        #expect(overlay.filter { $0.scope == .transient }.map(\.intent)
            == [.cancel, .movePrevious, .moveNext, .pagePrevious, .pageNext])
        let bar = ShortcutCatalog.active(for: .transient(.sheet(FocusSheet.bypass)), session: session)
        #expect(bar.filter { $0.scope == .transient }.map(\.intent) == [.cancel, .confirm])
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
            .transient(.palette), .transient(.rewind), .transient(.shortcuts), .transient(.sheet(FocusSheet.bypass)),
            .transient(.sheet(FocusSheet.field)),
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
        #expect(KeyLegend.entries.map(\.keys) == ["j k", "y", "a", "n", "r"])
        #expect(KeyLegend.entries.map(\.label) == ["move", "approve", "for the session", "deny", "reply"])
    }

    // MARK: Overlay

    @Test func theOverlayListsExactlyTheActiveShortcutsGroupedByScope() {
        let active = ShortcutCatalog.active(for: .approval(id), session: session)
        let groups = ShortcutGroup.groups(of: active)
        // What is nearest the keyboard comes right after what works anywhere.
        #expect(groups.map(\.title) == ["Anywhere", "Approval card", "Session", "Lists"])
        // One row per action, in the table's order: every active shortcut's key is on the row
        // of its action, and no row names a key that is not active.
        for group in groups {
            let scope = try! #require(Shortcut.Scope.allCases.first { ShortcutGroup.title(for: $0) == group.title })
            let inScope = active.filter { $0.scope == scope }
            for shortcut in inScope {
                if case .session = shortcut.intent { continue }
                let row = group.rows.first { $0.title == shortcut.title }
                #expect(row?.keys.components(separatedBy: " / ").contains(shortcut.hint) == true, "\(shortcut.id)")
            }
            #expect(Set(group.rows.map(\.title)).count == group.rows.count)
        }
        // Keys that do the same thing share a row.
        let anywhere = groups[0].rows
        #expect(anywhere.first { $0.title == "Next session" }?.keys == "⌃⇥ / ⌘]")
        #expect(groups[3].rows.first { $0.title == "Next" }?.keys == "J / ↓")
        let sessions = anywhere.first { $0.id == "session-1" }
        #expect(sessions?.keys == "⌥⌘1…9")
        #expect(sessions?.title == "Session 1 to 9")
        #expect(ShortcutOverlay.columns(groups).map { $0.map(\.title) } == [["Anywhere"], ["Approval card", "Session", "Lists"]])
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
