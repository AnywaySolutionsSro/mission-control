import MCProtocol
import SwiftUI

/// The New session panel's collapsed options: whether the session gets its own worktree.
struct NewSessionOptions: View {
    @Bindable var git: GitPanelModel
    @State var isExpanded: Bool

    init(git: GitPanelModel, isExpanded: Bool = false) {
        self.git = git
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Button(action: toggle) {
                HStack(spacing: Metrics.sm) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                    Text("Options")
                        .font(Typography.section)
                        .tracking(Typography.sectionTracking)
                    Text(verbatim: git.separateWorktree ? "· separate worktree" : "· same checkout")
                        .font(Typography.small)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Palette.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded {
                SettingsRow(
                    title: "Separate worktree",
                    detail: "A new mc/… branch from the project’s HEAD in its own folder, so sessions never share files."
                ) {
                    SettingsSwitch(isOn: $git.separateWorktree)
                }
            }
        }
    }

    func toggle() {
        isExpanded.toggle()
    }
}

/// Settings › Projects: whether new sessions start in their own worktree.
struct WorktreeDefaultCard: View {
    @Bindable var git: GitPanelModel

    var body: some View {
        SettingsCard(title: "New sessions") {
            SettingsRow(
                title: "Separate worktree by default",
                detail: "Each session gets its own git worktree and mc/… branch, kept in the host’s folder "
                    + "(Application Support › MissionControl › worktrees). Ended sessions’ worktrees are removed "
                    + "when they hold no work, and kept otherwise."
            ) {
                SettingsSwitch(isOn: $git.worktreeByDefault)
            }
        }
    }
}
