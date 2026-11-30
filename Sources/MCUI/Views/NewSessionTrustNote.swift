import MCProtocol
import SwiftUI

/// Under the permission picker of New session (New and Resume): why **Allow everything**
/// cannot start in this folder with Codex (`AppModel.newSessionBypassBlock`), and what to do
/// instead (CDX1). The sheet shows it only while there is such a block.
struct NewSessionTrustNote: View {
    let model: AppModel
    let block: BypassBlock

    static let untrusted = "Codex doesn't trust this folder yet"
    static let untrustedDetail = "Codex runs Allow everything only in a folder it trusts."
    static let checking = "Checking whether Codex trusts this folder…"
    static let unreadable = "Couldn't check whether Codex trusts this folder"
    static let worktree = "A new worktree is a folder Codex doesn't trust yet"
    static let worktreeDetail = "Codex runs Allow everything only in a folder it trusts. Turn off Separate worktree under Options, or use the Rules engine."
    static let recording = "Asking Codex to record that it trusts this folder…"

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            content(block)
        }
    }

    @ViewBuilder private func content(_ block: BypassBlock) -> some View {
        switch block {
        case .checking:
            HStack(spacing: Metrics.sm) {
                ProgressView().controlSize(.small)
                note(Self.checking, tone: Palette.textSecondary)
            }
        case .untrusted:
            headline(Self.untrusted, detail: Self.untrustedDetail)
            trustActions
        case .unreadable(let reason):
            headline(Self.unreadable, detail: reason)
            HStack(spacing: Metrics.sm) {
                Button(action: model.checkFolderTrustAgain) { PillLabel(title: "Check again", symbol: "arrow.clockwise", key: nil) }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
                rulesButton
            }
        case .worktree:
            headline(Self.worktree, detail: Self.worktreeDetail)
            rulesButton
        }
    }

    @ViewBuilder private var trustActions: some View {
        let entry = model.newSessionTrust
        if entry?.isRecording == true {
            HStack(spacing: Metrics.sm) {
                ProgressView().controlSize(.small)
                note(Self.recording, tone: Palette.textSecondary)
            }
        } else if entry?.isConfirming == true, let confirmation = model.trustFolderConfirmation {
            confirmBox(confirmation)
        } else {
            if let failure = entry?.failure {
                note(failure, tone: Palette.danger)
            }
            // Side by side when they fit the panel, else one under the other: the panel never widens.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Metrics.sm) { trustButton; rulesButton }
                VStack(alignment: .leading, spacing: Metrics.xs) { trustButton; rulesButton }
            }
        }
    }

    private func confirmBox(_ confirmation: String) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text(verbatim: confirmation)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            // The folder in full, as the Studio names it and as Touch ID signs it.
            Text(verbatim: CardText.plain(model.newSessionTrustPath ?? "", maxLength: AppModel.Limits.detail))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(2)
                .truncationMode(.head)
            note("Codex writes this into its own settings. Every later Codex session in this folder may then run without asking.", tone: Palette.textSecondary)
            HStack(spacing: Metrics.sm) {
                Button(action: model.confirmTrustFolder) { PillLabel(title: "Trust", symbol: "checkmark.shield", key: nil) }
                    .buttonStyle(PillStyle(kind: .primary))
                Button(action: model.cancelTrustFolder) { PillLabel(title: "Cancel", symbol: nil, key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
        }
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }

    private var trustButton: some View {
        Button(action: model.beginTrustFolder) { PillLabel(title: "Trust this folder in Codex…", symbol: "checkmark.shield", key: nil) }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
    }

    private var rulesButton: some View {
        Button(action: model.useRulesInstead) { PillLabel(title: "Use Rules engine instead", symbol: nil, key: nil) }
            .buttonStyle(PillStyle(kind: .quiet))
            .fixedSize()
    }

    private func headline(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: "lock.shield")
            }
            .font(Typography.secondary.weight(.semibold))
            .foregroundStyle(Palette.warning)
            note(detail, tone: Palette.textSecondary)
        }
    }

    private func note(_ text: String, tone: Color) -> some View {
        Text(verbatim: text)
            .font(Typography.secondary)
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
    }
}
