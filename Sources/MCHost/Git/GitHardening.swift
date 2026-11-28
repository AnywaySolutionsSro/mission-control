import Foundation
import MCProtocol

/// What every git the host runs itself is started with, so a repository an agent has been
/// writing in cannot make the host run a program of its choosing.
///
/// A repository's own config names programs git starts on ordinary commands: hooks
/// (`pre-push`, `post-checkout`), the ssh command, the signature checker, the fsmonitor and
/// remote helpers. One approved-looking `git config …`, or any write in a session that edits
/// freely, would otherwise turn the next panel refresh or confirmed push into running that
/// program as the host's user, outside every approval. Options on the command line win
/// over the repository's and the user's config.
enum GitHardening {
    static let options = [
        "-c", "core.fsmonitor=false",
        // No hook runs: not `pre-push` on a push, not `post-checkout` on a new worktree.
        "-c", "core.hooksPath=/dev/null",
        // The system's ssh, whatever the repository asks for.
        "-c", "core.sshCommand=ssh",
        // Nothing is verified or signed, so no signature program is ever started.
        "-c", "log.showSignature=false",
        "-c", "push.gpgSign=false",
        "-c", "gpg.program=/usr/bin/false",
        "-c", "gpg.ssh.program=/usr/bin/false",
        "-c", "gpg.x509.program=/usr/bin/false",
        // `ext::<command>` remotes run a command; never.
        "-c", "protocol.ext.allow=never",
    ]

    /// No prompt (the host has no terminal), no lock taken by a read, and no object fetched
    /// behind a read's back in a partial clone (which would run the remote's transport).
    static let environment = ["GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "LC_ALL=C"]

    /// What starts git with `environment` set (an argument array, never a shell).
    static let env = URL(fileURLWithPath: "/usr/bin/env")

    /// The arguments of `env` that run `git` with the whole hardening, then `args`:
    /// `<environment> <git> <options> <args>`.
    static func arguments(git: URL, _ args: [String]) -> [String] {
        environment + [git.path] + options + args
    }
}

/// Where a push goes, as `git remote get-url --push origin` resolved it (with every
/// `insteadOf` and `pushurl` rule of the repository applied).
enum PushDestination {
    static let maxLength = 300

    /// Only what reaches another machine over an encrypted, authenticated transport, or a
    /// repository on this Mac: `https://`, `ssh://`, `user@host:path`, an absolute path or
    /// `file://`. Never a transport helper (`ext::`, `fd::`), plain `http://` or `git://`.
    static func isAcceptable(_ url: String) -> Bool {
        guard !url.isEmpty, url.utf8.count <= 2_048, !url.contains("::"),
              !url.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == " " })
        else { return false }
        if url.hasPrefix("/") { return true }
        if let scheme = url.range(of: "://") {
            return ["https", "ssh", "file"].contains(url[..<scheme.lowerBound].lowercased())
        }
        // scp form: `[user@]host:path`, the host free of slashes.
        guard let colon = url.firstIndex(of: ":"), colon != url.startIndex else { return false }
        return !url[..<colon].contains("/") && !url.hasPrefix("-")
    }

    /// The destination as shown to the user: sanitized, bounded, and without the user name
    /// and password a URL may carry (`https://user:token@host/…`).
    static func display(_ url: String) -> String {
        var shown = url
        if let scheme = shown.range(of: "://") {
            let rest = shown[scheme.upperBound...]
            let authority = rest.prefix { $0 != "/" }
            if let at = authority.lastIndex(of: "@") {
                shown = String(shown[..<scheme.upperBound]) + String(rest[rest.index(after: at)...])
            }
        }
        return TextSanitizer.plain(shown, maxLength: maxLength)
    }
}
