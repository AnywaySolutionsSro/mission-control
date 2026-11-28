import MCProtocol
import SwiftUI

/// New session › Options: whether the session gets its own worktree.
struct WorktreeOptionRow: View {
    @Bindable var git: GitPanelModel

    var body: some View {
        SettingsRow(
            title: "Separate worktree",
            detail: "A new mc/… branch from the project’s HEAD in its own folder, so sessions never share files."
        ) {
            SettingsSwitch(isOn: $git.separateWorktree)
        }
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
