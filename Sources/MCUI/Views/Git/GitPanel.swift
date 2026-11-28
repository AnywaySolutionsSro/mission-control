import MCProtocol
import SwiftUI

/// A checkout's branch, sync state, pull request, CI checks and recent commits, with the
/// guarded actions. Push, Create draft PR and Remove worktree only ask the host for a
/// preview; the confirmation sheet (`GitConfirmSheet`) shows what will run.
struct GitPanel: View {
    let model: GitPanelModel
    let target: GitTarget
    /// The session's project, for "Project checkout…"; nil on a project's own panel.
    let projectPath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if let info = model.info[target] {
                header(info)
                if let problem = info.problem {
                    note("exclamationmark.triangle.fill", problem, Palette.danger)
                } else {
                    GitFacts(info: info)
                    GitPullRequestSection(model: model, info: info)
                    GitCommitList(commits: info.commits)
                    ForEach(info.keptWorktrees) { kept in
                        KeptWorktreeRow(model: model, kept: kept)
                    }
                    actions(info)
                }
            } else {
                note("hourglass", "Reading git on the host…", Palette.textTertiary)
            }
        }
    }

    private func header(_ info: GitInfo) -> some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(Palette.accent)
            Text(verbatim: GitStyle.branchLabel(info))
                .font(Typography.mono.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Metrics.sm)
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textSecondary)
            .help("Refresh (also every minute while shown)")
        }
    }

    private func actions(_ info: GitInfo) -> some View {
        HStack(spacing: Metrics.sm) {
            Button(action: push) { PillLabel(title: "Push…", symbol: "arrow.up", key: nil) }
                .buttonStyle(PillStyle(kind: .outline))
                .disabled(info.branch == nil)
                .help("Shows the exact git push first; nothing runs until you confirm")
            Button(action: createPullRequest) { PillLabel(title: "Create draft PR…", symbol: "plus", key: nil) }
                .buttonStyle(PillStyle(kind: .outline))
                .disabled(info.branch == nil || info.github != .available || info.pullRequest != nil)
            Spacer(minLength: 0)
            if projectPath != nil {
                Button(action: openProject) { PillLabel(title: "Project…", symbol: nil, key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .help("The project’s own checkout and its kept worktrees")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ symbol: String, _ text: String, _ color: Color) -> some View {
        SettingsNote(symbol: symbol, text: text, color: color)
    }

    func refresh() {
        model.refresh(target)
    }

    func push() {
        model.requestPreview(.push, for: target)
    }

    func createPullRequest() {
        model.requestPreview(.createDraftPR, for: target)
    }

    func openProject() {
        if let projectPath {
            model.showProject(projectPath)
        }
    }
}

/// Upstream, sync and changes, and the worktree path when there is one.
struct GitFacts: View {
    let info: GitInfo

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            Text(verbatim: GitStyle.upstreamLine(info) + " · " + GitStyle.changedLine(info.changedFiles))
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
            if let path = info.worktreePath {
                Text(verbatim: path)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
    }
}

/// The pull request (state, review, conflicts, Open PR) and its checks, or why there is none.
struct GitPullRequestSection: View {
    let model: GitPanelModel
    let info: GitInfo

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: "Pull request")
            if let pr = info.pullRequest {
                HStack(spacing: Metrics.sm) {
                    Chip(text: GitStyle.label(pr.state), tone: GitStyle.tone(pr.state))
                    Text(verbatim: "#\(pr.number) " + pr.title)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: Metrics.sm)
                    Button(action: openPullRequest) { PillLabel(title: "Open PR", symbol: "safari", key: nil) }
                        .buttonStyle(PillStyle(kind: .quiet))
                        .disabled(pr.url == nil)
                        .fixedSize()
                }
                let details = [GitStyle.review(pr.reviewDecision), GitStyle.mergeable(pr.mergeable), GitStyle.checksSummary(info.checks)]
                Text(verbatim: details.compactMap { $0 }.joined(separator: " · "))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                ForEach(Array(info.checks.prefix(GitStyle.maxShownChecks).enumerated()), id: \.offset) { _, check in
                    GitCheckRow(model: model, check: check)
                }
                if info.checks.count > GitStyle.maxShownChecks {
                    Text(verbatim: "+\(info.checks.count - GitStyle.maxShownChecks) more")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            } else {
                Text(verbatim: GitStyle.gitHubNote(info))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
    }

    func openPullRequest() {
        model.open(info.pullRequest?.url)
    }
}

struct GitCheckRow: View {
    let model: GitPanelModel
    let check: CICheck

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Circle()
                .fill(GitStyle.color(check.state))
                .frame(width: Metrics.dotSize, height: Metrics.dotSize)
            Text(verbatim: check.name)
                .font(Typography.small)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: check.state.rawValue)
                .font(Typography.small)
                .foregroundStyle(GitStyle.color(check.state))
            if check.url != nil {
                Button(action: openDetails) { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.textTertiary)
                    .help("Open on GitHub")
            }
        }
    }

    func openDetails() {
        model.open(check.url)
    }
}

struct GitCommitList: View {
    let commits: [GitCommit]

    var body: some View {
        if !commits.isEmpty {
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                SectionLabel(title: "Recent commits")
                ForEach(Array(commits.prefix(GitStyle.maxShownCommits).enumerated()), id: \.offset) { _, commit in
                    HStack(spacing: Metrics.sm) {
                        Text(verbatim: commit.sha)
                            .font(Typography.monoSmall)
                            .foregroundStyle(Palette.textTertiary)
                        Text(verbatim: commit.subject)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textPrimary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}

/// A worktree an ended session left with work in it, and its explicit Remove.
struct KeptWorktreeRow: View {
    let model: GitPanelModel
    let kept: KeptWorktree

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "square.stack.3d.up")
                .foregroundStyle(Palette.textTertiary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: kept.branch)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: "Kept · " + GitStyle.changedLine(kept.changedFiles) + " · \(kept.unmergedCommits) unmerged")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Button(action: remove) { PillLabel(title: "Remove worktree…", symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
        }
    }

    func remove() {
        model.requestPreview(.removeWorktree, for: .session(id: kept.sessionId))
    }
}
