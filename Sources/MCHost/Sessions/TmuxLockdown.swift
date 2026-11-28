import Foundation

/// The configuration the app's own tmux server runs with.
///
/// Whoever attaches to a session (the app's terminal pane, or `mc-relay` for the app's SSH
/// key) gets a tmux client. With tmux's default key bindings a client is a shell: the
/// prefix key opens the command prompt (`run-shell …`), a new window, a pasted buffer. So
/// the server is started with this file instead of the user's `~/.tmux.conf`: there is no
/// prefix key and no key binding in any table but the wheel's (`bindings`), which leaves a
/// client able to type into the pane it attached to and scroll its history. The host
/// drives sessions with tmux commands, never with bound keys, so nothing it does needs one.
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
            "# Octopod: written by the app on every start; edits are overwritten.",
            "# No prefix key and no key bindings: an attached client can only type into its pane.",
            "set-option -g prefix None",
            "set-option -g prefix2 None",
        ]
        lines += keyTables.map { "unbind-key -a -T \($0)" }
        // The mouse reaches tmux only for the wheel bindings below (the app's terminal
        // reports nothing else), so the wheel scrolls the pane's history.
        lines.append("set-option -g mouse on")
        lines += bindings.map(line)
        return lines.joined(separator: "\n") + "\n"
    }()

    /// When the wheel goes to the pane itself: it is in copy mode already, or its program
    /// asked for the mouse. A format test (`if-shell -F`), never a shell.
    static let wheelGoesToPane = "#{||:#{pane_in_mode},#{mouse_any_flag}}"

    /// The first wheel tick both enters copy mode and scrolls (tmux's own default only enters).
    static let enterAndScroll = "copy-mode -e ; send-keys -X -N 3 scroll-up"

    /// The only bindings: the wheel scrolls the pane's history (copy mode, left again at the
    /// bottom or on any key), or goes to a program that asked for the mouse. None of them
    /// runs a program, opens a prompt or reads a file.
    public static let bindings: [[String]] = [
        ["bind-key", "-T", "root", "WheelUpPane", "if-shell", "-F", wheelGoesToPane, "send-keys -M", enterAndScroll],
        ["bind-key", "-T", "root", "WheelDownPane", "if-shell", "-F", wheelGoesToPane, "send-keys -M"],
    ] + ["copy-mode", "copy-mode-vi"].flatMap { table in
        [
            ["bind-key", "-T", table, "WheelUpPane", "send-keys", "-X", "-N", "3", "scroll-up"],
            ["bind-key", "-T", table, "WheelDownPane", "send-keys", "-X", "-N", "3", "scroll-down"],
            ["bind-key", "-T", table, "Any", "send-keys", "-X", "cancel"],
        ]
    }

    /// A binding as a config line: a word that is not plain goes in single quotes (no
    /// expansion in them); none of the bindings holds a quote.
    static func line(_ binding: [String]) -> String {
        binding.map { word in
            let plain = word.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "-") }
            return plain ? word : "'" + word + "'"
        }.joined(separator: " ")
    }
}
