import MCProtocol
import SwiftUI

/// Shows exactly what a writing git action will run, where, and until when the host
/// accepts the confirmation. Only Run sends the host's single-use token.
struct GitConfirmSheet: View {
    let model: GitPanelModel
    let preview: GitActionPreview

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text(verbatim: GitStyle.title(preview.action))
                .font(Typography.headline)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: GitStyle.explanation(preview.action))
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            SectionLabel(title: "Runs on the host in")
            Text(verbatim: preview.directory)
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(2)
                .truncationMode(.head)
            Text(verbatim: GitStyle.commandLine(preview.command))
                .font(Typography.mono)
                .foregroundStyle(Palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Metrics.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            if let destination = preview.destination {
                SectionLabel(title: "Publishes to")
                Text(verbatim: CardText.plain(destination, maxLength: AppModel.Limits.summary))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            SettingsNote(symbol: "clock", text: "This confirmation works once, within two minutes of the preview.")
            HStack(spacing: Metrics.sm) {
                Spacer()
                Button(action: cancel) { PillLabel(title: "Cancel", symbol: nil, key: "esc") }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .keyboardShortcut(.cancelAction)
                Button(action: run) { PillLabel(title: "Run", symbol: "checkmark", key: nil) }
                    .buttonStyle(PillStyle(kind: preview.action == .removeWorktree ? .deny : .primary))
                    .fixedSize()
            }
        }
        .padding(Metrics.xl)
        .frame(width: 480)
        .background(Layers.sheet)
    }

    func cancel() {
        model.cancelPreview()
    }

    func run() {
        model.confirm()
    }
}

/// The window's Git sheets: a project's panel, and the confirmation of a writing action.
struct GitSheets: ViewModifier {
    @Bindable var model: GitPanelModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.sheet, content: projectPanel)
            .background {
                Color.clear.sheet(item: $model.preview, content: confirmation)
            }
    }

    func projectPanel(_ sheet: GitSheet) -> some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            GitPanel(model: model, target: sheet.target, projectPath: nil)
                .modifier(GitRefresh(model: model, target: sheet.target))
            HStack {
                Spacer()
                Button(action: model.closeSheet) { PillLabel(title: "Done", symbol: nil, key: nil) }
                    .buttonStyle(PillStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
            }
        }
        .padding(Metrics.xl)
        .frame(width: 480)
        .background(Layers.sheet)
    }

    func confirmation(_ preview: GitActionPreview) -> some View {
        GitConfirmSheet(model: model, preview: preview)
    }
}

/// A project's Git at a glance, with its full panel one click away (for the project page).
struct ProjectGitCard: View {
    let model: GitPanelModel
    let projectPath: String

    var body: some View {
        let info = model.info[.project(path: projectPath)]
        HStack(spacing: Metrics.sm) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(Palette.accent)
            Text(verbatim: info.map(GitStyle.branchLabel) ?? "Git")
                .font(Typography.mono.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
            if let pr = info?.pullRequest {
                Chip(text: "#\(pr.number) " + GitStyle.label(pr.state), tone: GitStyle.tone(pr.state))
            }
            Spacer(minLength: Metrics.sm)
            Button(action: open) { PillLabel(title: "Git…", symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .modifier(GitRefresh(model: model, target: .project(path: projectPath)))
    }

    func open() {
        model.showProject(projectPath)
    }
}
