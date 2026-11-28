import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The composer in its states, dark and light, at the bottom of a canvas (the suggestion
/// list opens upward).
@MainActor
struct ComposerSnapshotTests {
    static let size = CGSize(width: 760, height: 340)

    func composer(
        _ text: String, agent: AgentKind = .claude, mode: PermissionMode = .rules, modelName: String? = nil,
        contextUsed: Double? = nil, isSending: Bool = false, disabledReason: String? = nil
    ) -> some View {
        Canvas(alignment: .bottom) {
            Composer(
                text: .constant(text), isFocused: .constant(false), agent: agent, permissionMode: mode,
                modelName: modelName, contextUsed: contextUsed, isSending: isSending,
                disabledReason: disabledReason, onSend: {})
        }
    }

    @Test func empty() {
        assertAppearances(of: composer(""), size: Self.size, named: "composer-empty")
    }

    @Test func multiLineDraftWithModelAndContext() {
        let draft = "Fix the flaky login test.\nThen run the whole suite,\nand push when it is green."
        assertAppearances(
            of: composer(draft, modelName: "Opus", contextUsed: 0.34), size: Self.size, named: "composer-multiline")
    }

    @Test func suggestionsOpen() {
        assertAppearances(of: composer("/co", modelName: "Opus"), size: Self.size, named: "composer-suggestions")
    }

    @Test func disabled() {
        assertAppearances(
            of: composer("", disabledReason: Composer.disconnected), size: Self.size, named: "composer-disconnected")
        assertAppearances(
            of: composer("Half-written note", disabledReason: Composer.ended), size: Self.size, named: "composer-ended")
    }

    @Test func sending() {
        assertAppearances(of: composer("Ship it", isSending: true), size: Self.size, named: "composer-sending")
    }

    @Test func codexChips() {
        assertAppearances(
            of: composer("/a", agent: .codex, mode: .bypass, modelName: "gpt-5.1-codex", contextUsed: 0.72),
            size: Self.size, named: "composer-codex")
    }
}
