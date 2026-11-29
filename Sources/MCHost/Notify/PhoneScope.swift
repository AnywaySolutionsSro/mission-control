import Foundation
import MCProtocol

/// What a phone push may offer for a decision. There is no setting that widens this.
///
/// Both ntfy topics are bearer channels: whoever runs the server or learns a topic sees
/// the Approve button's token and can post it back. So Approve is offered only for a
/// closed list of test runners (`runners`), and everything else gets Deny alone:
/// - the rules engine did not escalate it, and its hook ran inside the session's checkout;
/// - it is a `Bash` command the push shows in full: short, one line, no hidden characters;
/// - it is exactly one runner, optionally followed by plain words (test names or relative
///   paths): no option, no shell syntax of any kind, nothing absolute, no `..`;
/// - nothing in it looks like a credential, because the text passes through the ntfy server.
public enum PhoneScope {
    /// The longest command a push shows in full. Longer ones are never approved by phone.
    public static let maxCommandLength = 80
    static let laptopHint = " — open on laptop to approve"

    /// The only commands a phone may approve, each spelled exactly like this.
    public static let runners = [
        "npm test", "pnpm test", "yarn test", "swift test", "pytest", "cargo test", "go test", "make test",
    ]
    /// `go test ./...`: every package below the project.
    static let everyPackage = "./..."

    public struct Offer: Equatable, Sendable {
        /// The push text.
        public let text: String
        public let mayApprove: Bool
    }

    /// Checked when the push is built and again when an approve token comes back.
    public static func mayApprove(_ record: DecisionRecord) -> Bool {
        let command = record.detail
        return record.status == .pending
            && record.toolName == "Bash"
            && record.ruleReason == HostEngine.undecidedReason
            && !record.detailTruncated
            // In the background, with a timeout or outside the sandbox: not a plain test run.
            // What "for this session" would add does not count: the phone only allows once.
            && record.notes.allSatisfy { $0.hasPrefix(ApprovalBroker.sessionNotePrefix) }
            && command.count <= maxCommandLength
            // Shown exactly as it will run: sanitising changes nothing and the headline ends with it.
            && TextSanitizer.plain(command, maxLength: maxCommandLength) == command
            && record.headline.hasSuffix(" · Bash: " + command)
            && isTestRun(command)
            && !looksSecret(command)
    }

    /// The headline with the command when Approve is offered; otherwise only the project
    /// and tool, as headline-only pushes always were. `hookInProject`: the request's hook
    /// ran inside the session's own checkout (`HostEngine.hookRanInside`); a command that
    /// runs anywhere else is never approved by phone, whatever it says.
    public static func offer(for record: DecisionRecord, project: String, hookInProject: Bool) -> Offer {
        guard hookInProject, mayApprove(record) else {
            let base = Headline.notification(toolName: record.toolName, project: project)
            return Offer(text: base + laptopHint, mayApprove: false)
        }
        return Offer(text: record.headline, mayApprove: true)
    }

    /// One of `runners`, then nothing or plain words separated by single spaces. Strict on
    /// purpose: a refused command is still approvable on the laptop.
    static func isTestRun(_ command: String) -> Bool {
        runners.contains { runner in
            guard command == runner || command.hasPrefix(runner + " ") else { return false }
            let words = command.dropFirst(runner.count).split(separator: " ", omittingEmptySubsequences: false).dropFirst()
            return words.allSatisfy(isPlainWord)
        }
    }

    private static let wordStart = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
    private static let wordScalars = wordStart.union(CharacterSet(charactersIn: "./:-"))

    /// A test name or a relative path: letters, digits and `_ . / : -` only, starting with a
    /// letter, digit or `_` (so never an option, an absolute path or a hidden file), and
    /// never climbing with `..`. Every shell metacharacter is outside this alphabet.
    static func isPlainWord(_ word: Substring) -> Bool {
        guard word != everyPackage else { return true }
        guard let first = word.unicodeScalars.first, wordStart.contains(first) else { return false }
        return word.unicodeScalars.allSatisfy(wordScalars.contains) && !word.contains("..")
    }

    private static let secretWords = [
        "secret", "token", "passw", "pwd", "apikey", "api_key", "api-key", "bearer", "authorization", "credential",
        "private", "sk-", "ghp_", "gho_", "github_pat_", "xox", "akia", "-----begin", "://",
    ]
    static let maxOpaqueRun = 24

    /// A credential word, a URL (which may embed credentials), or a long run of
    /// letters and digits mixed as random keys are.
    static func looksSecret(_ text: String) -> Bool {
        let folded = text.lowercased()
        guard !secretWords.contains(where: folded.contains) else { return true }
        let opaque = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+/_-="))
        return text.unicodeScalars.split(whereSeparator: { !opaque.contains($0) }).contains { run in
            run.count >= maxOpaqueRun
                && run.contains(where: CharacterSet.decimalDigits.contains)
                && run.contains(where: CharacterSet.letters.contains)
        }
    }
}
