import MCProtocol
import SwiftUI

/// The session header's Git chip: branch, ahead/behind and a CI dot. Clicking it opens
/// the session's Git panel in a popover.
struct GitChip: View {
    let model: GitPanelModel
    let info: GitInfo
    let projectPath: String
    @State var isOpen = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: info.worktreePath == nil ? "arrow.triangle.branch" : "square.stack.3d.up")
                    .font(.system(size: 9, weight: .bold))
                Text(verbatim: GitStyle.branchLabel(info))
                    .font(Typography.small.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160)
                if let sync = GitStyle.sync(ahead: info.ahead, behind: info.behind) {
                    Text(verbatim: sync).font(Typography.small)
                }
                if let state = GitStyle.overall(info.checks) {
                    Circle()
                        .fill(GitStyle.color(state))
                        .frame(width: Metrics.dotSize, height: Metrics.dotSize)
                }
            }
            .foregroundStyle(info.problem == nil ? Palette.textSecondary : Palette.danger)
            .padding(.horizontal, Metrics.sm)
            .padding(.vertical, 3)
            .background(Palette.neutralSoft, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(info.worktreePath == nil ? "Git: branch, pull request and checks" : "Git: this session’s own worktree")
        .popover(isPresented: $isOpen, arrowEdge: .bottom, content: panel)
    }

    func panel() -> some View {
        GitPanel(model: model, target: info.target, projectPath: projectPath)
            .padding(Metrics.lg)
            .frame(width: 420)
    }

    func toggle() {
        isOpen.toggle()
    }
}

/// A session's Git chip as one header item: it keeps the session's Git facts fresh while
/// on screen and shows the chip once the host has answered. Place it with one line,
/// `SessionGitChip(model: model, sessionId: session.id, projectPath: session.projectPath)`.
struct SessionGitChip: View {
    let model: AppModel
    let sessionId: String
    let projectPath: String

    var body: some View {
        SessionGitChipFace(model: model, sessionId: sessionId, projectPath: projectPath)
            .modifier(GitRefresh(model: model.git, target: .session(id: sessionId)))
    }
}

/// The session's Git chip alone, once the host has answered, with nothing that runs: for a
/// place that may build it more than once (a `ViewThatFits` measures each of its choices),
/// whose container keeps the facts fresh (`GitRefresh`) once.
struct SessionGitChipFace: View {
    let model: AppModel
    let sessionId: String
    let projectPath: String

    var body: some View {
        // A stack, so the line keeps its place (and a refresh on it runs) while there is no
        // chip to show yet.
        HStack(spacing: 0) {
            if model.isGitProject(projectPath), let info = model.git.info[.session(id: sessionId)] {
                GitChip(model: model.git, info: info, projectPath: projectPath).fixedSize()
            }
        }
    }
}

/// Refreshes a target's Git facts while the view it is attached to is on screen.
struct GitRefresh: ViewModifier {
    let model: GitPanelModel
    let target: GitTarget

    func body(content: Content) -> some View {
        content.task(id: target, refresh)
    }

    @Sendable func refresh() async {
        await model.keepRefreshed(target)
    }
}
