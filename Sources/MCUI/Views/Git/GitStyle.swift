import MCProtocol
import SwiftUI

/// How the Git panel words and colours the host's facts. Checks and pull requests use
/// green / amber / red for passed / pending / failed; everything else stays neutral.
enum GitStyle {
    static let maxShownChecks = 8
    static let maxShownCommits = 5

    static func color(_ state: CheckState) -> Color {
        switch state {
        case .passed: Palette.success
        case .pending: Palette.warning
        case .failed: Palette.danger
        case .skipped, .unknown: Palette.textTertiary
        }
    }

    static func label(_ state: PullRequestState) -> String {
        switch state {
        case .open: "Open"
        case .draft: "Draft"
        case .merged: "Merged"
        case .closed: "Closed"
        case .unknown: "Unknown"
        }
    }

    static func tone(_ state: PullRequestState) -> ChipTone {
        switch state {
        case .open: .success
        case .draft, .closed, .unknown: .neutral
        case .merged: .accent
        }
    }

    static func review(_ decision: ReviewDecision) -> String? {
        switch decision {
        case .approved: "Approved"
        case .changesRequested: "Changes requested"
        case .reviewRequired: "Review required"
        case .none: nil
        }
    }

    static func mergeable(_ value: Mergeability) -> String? {
        switch value {
        case .mergeable: "No conflicts"
        case .conflicting: "Has conflicts"
        case .unknown: nil
        }
    }

    /// The branch, else where a detached HEAD is, else a plain "Git".
    static func branchLabel(_ info: GitInfo) -> String {
        if let branch = info.branch { return branch }
        if let sha = info.headSha { return "detached at " + sha }
        return "Git"
    }

    /// `↑2 ↓1`, or nil when in sync.
    static func sync(ahead: Int, behind: Int) -> String? {
        let parts = (ahead > 0 ? ["↑\(ahead)"] : []) + (behind > 0 ? ["↓\(behind)"] : [])
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func upstreamLine(_ info: GitInfo) -> String {
        guard let upstream = info.upstream else { return "No upstream yet" }
        return upstream + (sync(ahead: info.ahead, behind: info.behind).map { " · " + $0 } ?? " · in sync")
    }

    static func changedLine(_ count: Int) -> String {
        switch count {
        case 0: "No uncommitted changes"
        case 1: "1 changed file"
        default: "\(count) changed files"
        }
    }

    /// The worst state among the checks: failed, else pending, else passed.
    static func overall(_ checks: [CICheck]) -> CheckState? {
        let states = Set(checks.map(\.state))
        for state in [CheckState.failed, .pending, .passed] where states.contains(state) {
            return state
        }
        return checks.isEmpty ? nil : .skipped
    }

    static func checksSummary(_ checks: [CICheck]) -> String {
        let counts = [CheckState.passed, .failed, .pending, .skipped].compactMap { state -> String? in
            let count = checks.filter { $0.state == state }.count
            return count == 0 ? nil : "\(count) \(state.rawValue)"
        }
        return counts.isEmpty ? "No checks" : counts.joined(separator: " · ")
    }

    /// Why no pull request is shown.
    static func gitHubNote(_ info: GitInfo) -> String {
        switch info.github {
        case .available: info.branch == nil ? "Check out a branch to see its pull request." : "No pull request for this branch yet."
        case .notInstalled: "GitHub’s gh isn’t installed on the host."
        case .signedOut: "gh isn’t signed in on the host (gh auth login)."
        case .failed: info.githubProblem ?? "GitHub could not be asked."
        case .unknown: "GitHub was not asked."
        }
    }

    static func title(_ action: GitAction) -> String {
        switch action {
        case .push: "Push branch"
        case .createDraftPR: "Create draft pull request"
        case .removeWorktree: "Remove worktree"
        }
    }

    static func explanation(_ action: GitAction) -> String {
        switch action {
        case .push: "Sends this branch’s commits to origin and sets it as the upstream. Never forced."
        case .createDraftPR: "Opens a draft pull request for this branch on GitHub, titled from its commits. Nothing is merged."
        case .removeWorktree: "Deletes the worktree folder. Git refuses if it has uncommitted changes; the branch stays unless it is merged."
        }
    }

    /// The command as one line: plain arguments as they are, others single-quoted.
    static func commandLine(_ command: [String]) -> String {
        command.map { ShellQuote.isSafeRemoteArgument($0) && !$0.contains(" ") ? $0 : ShellQuote.quote($0) }
            .joined(separator: " ")
    }
}
