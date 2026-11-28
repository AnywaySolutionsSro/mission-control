import Foundation
import MCProtocol

/// What a phone push may offer for a decision. There is no setting that widens this.
///
/// Approve is offered only when all of these hold; everything else gets Deny alone:
/// - the rules engine did not escalate it (escalated: secrets, push and deploy, destructive
///   commands, edits outside the project, anything it could not parse);
/// - it is a `Bash` command the push shows in full: short, one line, no hidden characters;
/// - the command names nothing outside the project (no absolute or home path, `..`,
///   variable, substitution or redirection), judged from its text alone and strictly;
/// - nothing in it looks like a credential, because the text passes through the ntfy server.
public enum PhoneScope {
    /// The longest command a push shows in full. Longer ones are never approved by phone.
    public static let maxCommandLength = 80
    static let laptopHint = " — open on laptop to approve"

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
            && !command.isEmpty
            && command.count <= maxCommandLength
            // Shown exactly as it will run: sanitising changes nothing and the headline ends with it.
            && TextSanitizer.plain(command, maxLength: maxCommandLength) == command
            && record.headline.hasSuffix(" · Bash: " + command)
            && staysInProject(command)
            && !looksSecret(command)
    }

    /// The headline with the command when Approve is offered; otherwise only the project
    /// and tool, as headline-only pushes always were.
    public static func offer(for record: DecisionRecord, project: String) -> Offer {
        guard mayApprove(record) else {
            let base = Headline.notification(toolName: record.toolName, project: project)
            return Offer(text: base + laptopHint, mayApprove: false)
        }
        return Offer(text: record.headline, mayApprove: true)
    }

    private static let outsideMarkers: [Character] = ["$", "`", "~", ">", "<", "\\"]

    /// False for any word that could name a place outside the project. Strict on purpose:
    /// a refused command is still approvable on the laptop.
    static func staysInProject(_ command: String) -> Bool {
        guard !command.contains(where: outsideMarkers.contains) else { return false }
        let separators = CharacterSet(charactersIn: " \t\"'=:,;|&()")
        return command.components(separatedBy: separators).allSatisfy { word in
            // An absolute path, one glued to an option (`-I/usr/include`), or one that climbs.
            !word.hasPrefix("/") && !(word.hasPrefix("-") && word.contains("/"))
                && !word.split(separator: "/", omittingEmptySubsequences: false).contains("..")
        }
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
