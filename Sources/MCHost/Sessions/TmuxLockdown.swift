import Foundation

/// The configuration the app's own tmux server runs with.
///
/// Whoever attaches to a session (the app's terminal pane, or `mc-relay` for the app's SSH
/// key) gets a tmux client. With tmux's default key bindings a client is a shell: the
/// prefix key opens the command prompt (`run-shell …`), a new window, a pasted buffer. So
/// the server is started with this file instead of the user's `~/.tmux.conf`: there is no
/// prefix key and no key binding in any table, which leaves a client able to do one thing,
/// type into the pane it attached to. The host drives sessions with tmux commands, never
/// with bound keys, so nothing it does needs one.
public enum TmuxLockdown {
    /// The key tables tmux ships bindings in.
    static let keyTables = ["prefix", "root", "copy-mode", "copy-mode-vi"]

    /// The table a `list-keys` line binds a key in (`bind-key [-r] -T <table> <key> …`), when
    /// its name is a plain word.
    static func keyTable(_ line: Substring) -> String? {
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard words.first == "bind-key", let flag = words.firstIndex(of: "-T"), flag + 1 < words.endIndex else { return nil }
        let table = words[flag + 1]
        let plain = table.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-" || $0 == "_") }
        return plain ? String(table) : nil
    }

    public static let config: String = {
        var lines = [
            "# AI Mission Control: written by the app on every start; edits are overwritten.",
            "# No prefix key and no key bindings: an attached client can only type into its pane.",
            "set-option -g prefix None",
            "set-option -g prefix2 None",
        ]
        lines += keyTables.map { "unbind-key -a -T \($0)" }
        // Without bindings the mouse could only be swallowed; the terminal keeps it.
        lines.append("set-option -g mouse off")
        return lines.joined(separator: "\n") + "\n"
    }()
}
