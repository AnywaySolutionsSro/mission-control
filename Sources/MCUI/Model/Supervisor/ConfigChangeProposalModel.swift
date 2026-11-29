import Foundation
import MCProtocol

/// A change to the agents' config the doctor proposes (spec §15.4): its files, the host's
/// whole diff and where the backup goes. What Apply sends is only the message id; the host
/// writes what it stored. The diff is drawn as it is, so it must hold nothing a card
/// cannot show faithfully (`intact`).
public struct ConfigChangeProposalModel: Equatable, Sendable {
    /// One file of the change, as the card lists it.
    public struct File: Equatable, Sendable {
        public let displayPath: String
        /// "new file · 41 lines · will be executable", or "19 lines changed".
        public let summary: String
    }

    /// UTF-8 bytes of the diffs of one change together, as the host bounds them.
    public static let maxDiffBytes = 64 << 10
    /// UTF-8 bytes of the backup folder's name.
    public static let folderBytes = 64

    public let files: [File]
    public let backupFolder: String
    /// Every file's diff, one after another (without the last line break): the text Apply
    /// needs read in full.
    public let diff: String
    /// No hidden character and within its bound; otherwise the change is shown, never applied.
    public let intact: Bool
    /// Each file's `newSHA256`, in order: a laptop's proof is bound to them.
    public let newHashes: [String]
    /// It changes `AGENTS.md` or `CLAUDE.md`, which every agent working in the project reads.
    public let changesInstructions: Bool
    /// It changes a file of the project that is usually committed, so it reaches the repository.
    public let sharedWithRepository: Bool

    /// The targets of instructions, and of a project's committed files.
    static let instructionTargets: Set<String> = ["agents-md", "claude-md"]
    static let committedTargets: Set<String> = ["claude-project-settings", "project-mcp", "agents-md", "claude-md"]

    /// Nil for another action, a change of no file, or a path or folder name a card would
    /// have to change to show.
    init?(_ action: ThreadAction) {
        guard case .configChange(let changes, let folder, _) = action, (1...ThreadAction.maxConfigFiles).contains(changes.count),
              ActionCardText.isClean(folder, maxBytes: Self.folderBytes),
              changes.allSatisfy({ ActionCardText.isClean($0.displayPath, maxBytes: ActionCardLimits.pathBytes) })
        else { return nil }
        files = changes.map { File(displayPath: $0.displayPath, summary: Self.summary($0)) }
        backupFolder = folder
        let joined = changes.map(\.diff).joined()
        diff = joined.hasSuffix("\n") ? String(joined.dropLast()) : joined
        intact = diff.utf8.count <= Self.maxDiffBytes && !Self.hasHiddenScalars(diff)
        newHashes = changes.map(\.newSHA256)
        changesInstructions = changes.contains { Self.instructionTargets.contains($0.target) }
        sharedWithRepository = changes.contains { Self.committedTargets.contains($0.target) }
    }

    static func summary(_ change: ConfigFileChange) -> String {
        let changed = change.diff.split(separator: "\n", omittingEmptySubsequences: false).dropFirst(2)
            .filter { $0.hasPrefix("+") || $0.hasPrefix("-") }.count
        guard change.isNew else { return changed == 1 ? "1 line changed" : "\(changed) lines changed" }
        return "new file · " + (changed == 1 ? "1 line" : "\(changed) lines") + (change.executable ? " · will be executable" : "")
    }

    private static let hidden: Set<Unicode.GeneralCategory> = [
        .control, .format, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
    ]

    /// A scalar the card could not show as it is (a newline and a tab are fine).
    static func hasHiddenScalars(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0 != "\n" && $0 != "\t" && hidden.contains($0.properties.generalCategory) }
    }
}
