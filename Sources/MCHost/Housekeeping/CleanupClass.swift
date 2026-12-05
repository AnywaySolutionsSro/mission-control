import Foundation

/// What housekeeping may do with one leftover, decided by the host per item (never by a
/// model, never by a client). Everything but `needsReview` and `never` may be removed
/// without asking; `needsReview` waits for the user's click; `never` is not removed at all.
///
/// The classifiers below are pure over facts the scanner gathered. They fail closed: every
/// fact has to hold for an automatic class, and a fact that could not be established is
/// passed as the unsafe value.
enum CleanupClass: String, Sendable, CaseIterable {
    /// A worktree the app made for a session that ended, with nothing unmerged or unpushed.
    case appWorktree
    /// A build folder at the top of such a worktree.
    case appBuildFolder
    /// A build folder in a project's own checkout or a worktree the user made.
    case buildFolder
    /// A Claude Code session's scratch folder.
    case scratchpad
    /// A folder under the app's data folder that the app can recreate.
    case appCache
    /// The journal folder of a broker that has ended.
    case brokerJournal
    /// Safe by the rules, but not the app's to take by itself.
    case needsReview
    case never

    enum Removal: Equatable, Sendable {
        /// `git worktree remove`, then `git branch -d`: git refuses what is not clean and merged.
        case git
        /// To the Trash, where it can be put back.
        case trash
        /// Deleted for good: only what the app made and can make again, and what a broker
        /// that certainly ended left of a session the host no longer has.
        case permanent
        case none
    }

    var removal: Removal {
        switch self {
        case .appWorktree: .git
        case .buildFolder, .scratchpad: .trash
        case .appBuildFolder, .appCache, .brokerJournal: .permanent
        case .needsReview, .never: .none
        }
    }

    /// What an automatic run may take.
    var isAutomatic: Bool {
        removal != .none
    }
}

/// What git and the registry said about one worktree; classification is pure over this.
struct WorktreeFacts: Equatable, Sendable {
    /// In the app's `WorktreeRegistry`, and really under the app's worktrees folder.
    var isAppMade: Bool
    /// The registry record's session is gone.
    var sessionEnded: Bool
    /// A session the host knows works in it.
    var isLive: Bool
    var isLocked: Bool
    /// Its real path is itself, inside `DiskScope`, under no exclusion, the user's, on this volume.
    var inScope: Bool
    var quietForADay: Bool
    /// `git status --porcelain` is empty: nothing uncommitted, nothing untracked.
    var isClean: Bool
    /// Another local branch that contains its HEAD.
    var mergedInto: String?
    var hasRemote: Bool
    /// A remote-tracking branch contains its HEAD.
    var isOnRemote: Bool
}

extension CleanupClass {
    static let outsideNote = "outside the folders housekeeping may touch"
    /// `git worktree remove` takes the files git ignores along: said wherever an app worktree is offered or logged.
    static let appWorktreeLoss = "files git ignores in it are deleted with it; "
    /// A worktree or an app worktree's build folder is left alone for this long after a change.
    static let dayQuiet: TimeInterval = 86_400

    static func worktree(_ facts: WorktreeFacts) -> (CleanupClass, note: String) {
        if facts.isLive { return (.never, "a session is using it") }
        if facts.isLocked { return (.never, "git has it locked") }
        if !facts.inScope { return (.never, outsideNote) }
        if !facts.quietForADay { return (.never, "changed in the last day") }
        if !facts.isClean { return (.never, "has uncommitted or untracked changes") }
        guard let merged = facts.mergedInto else { return (.never, "its commits are in no other branch") }
        if facts.isAppMade, !facts.sessionEnded { return (.never, "its session has not ended") }
        // Ruled: merged locally but not on the remote is for review, not `never`: the commits
        // are in a local branch that stays, so removing the worktree loses nothing.
        if facts.hasRemote, !facts.isOnRemote { return (.needsReview, "clean, merged into \(merged) here, but not pushed") }
        if !facts.isAppMade { return (.needsReview, "clean, merged into \(merged), no session uses it") }
        // (First, so that a long branch name can never push it past the note's length.)
        return (.appWorktree, appWorktreeLoss + "clean, merged into \(merged)\(facts.hasRemote ? " and pushed" : ""), its session ended")
    }

    /// `quiet` is how long nothing at the top of the checkout changed; `days` is how long a
    /// project's own checkout must be quiet (the setting, at least one), an app worktree's a
    /// day. `isWorkedOn`: Octopod ran a session in the checkout lately, or the user listed
    /// it; a project's build folder in any other checkout (one that is only run, whose
    /// `node_modules` would be missed) waits for the click.
    static func buildFolder(
        inAppWorktree: Bool, ignoredByGit: Bool, isLive: Bool, inScope: Bool, quiet: TimeInterval, days: Int = 7,
        isWorkedOn: Bool = false
    ) -> (CleanupClass, note: String) {
        if isLive { return (.never, "a session works in this checkout") }
        if !inScope { return (.never, outsideNote) }
        if !ignoredByGit { return (.never, "git does not ignore it: it may hold source") }
        let note = "ignored by git (it can be built again), no session works here"
        // (A time that is not a number fails the comparison: it reads as not quiet.)
        guard quiet >= (inAppWorktree ? dayQuiet : period(days)) else { return (.needsReview, note) }
        if inAppWorktree { return (.appBuildFolder, note) }
        guard isWorkedOn else { return (.needsReview, notWorkedOnNote) }
        return (.buildFolder, note)
    }

    static let notWorkedOnNote = "ignored by git, but no Octopod session worked here lately and it is not listed in Settings"

    /// `age` is how long nothing anywhere in the scratchpad changed; `days` how old it must
    /// be (the setting, at least one). `projectIsKnown`: its name is exactly that of a
    /// project, session folder or app worktree the host knows; any other scratchpad (a
    /// `claude` run in a terminal) is never automatic.
    static func scratchpad(
        projectIsLive: Bool, projectIsKnown: Bool, age: TimeInterval, ownedByUser: Bool, days: Int = 7
    ) -> (CleanupClass, note: String) {
        if !ownedByUser { return (.never, "not owned by you") }
        if projectIsLive { return (.never, "a session runs in its project") }
        guard age >= period(days) else { return (.never, recentScratchNote(days: days)) }
        guard projectIsKnown else { return (.needsReview, "\(named(days, article: true)) old, of a session Octopod did not run") }
        return (.scratchpad, "a scratch folder of a session that ended over \(named(days, article: true)) ago")
    }

    /// "used in the last week", "… day" or "… 3 days".
    static func recentScratchNote(days: Int) -> String {
        "used in the last " + named(days, article: false)
    }

    /// `days` (at least one) as a time.
    private static func period(_ days: Int) -> TimeInterval {
        TimeInterval(max(days, 1)) * dayQuiet
    }

    /// A week and a day by name ("a week", or "week" without the article); other counts as "3 days".
    private static func named(_ days: Int, article: Bool) -> String {
        let days = max(days, 1)
        let name = [1: "day", 7: "week"][days]
        return name.map { article ? "a " + $0 : $0 } ?? "\(days) days"
    }
}
