import Foundation

/// The Codex TUI's first-run dialogs (codex-cli 0.172, research codex.md §4). Accepting
/// either one writes the user's global `~/.codex/config.toml` (folder trust, or trust for
/// every new hook, the user's own included), so Mission Control never answers them: a
/// match means the session needs the user in the terminal. There is deliberately no
/// table of keys to press.
public enum CodexDialog: String, CaseIterable, Sendable {
    case folderTrust
    case hookReview

    /// Text the dialog shows.
    var marker: String {
        switch self {
        case .folderTrust: "Trust this folder?"
        case .hookReview: "Hooks need review"
        }
    }

    /// The dialog a captured pane shows, if any.
    public static func detect(in screen: String) -> CodexDialog? {
        allCases.first { screen.contains($0.marker) }
    }
}
