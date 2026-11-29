import MCProtocol
import SwiftUI

/// Settings › Projects: where the Studio finds projects (W4-ROOTS), on both Macs. Each
/// change goes to the Studio at once and is saved there; nothing waits for a Save button.
struct ProjectSourcesCard: View {
    let model: AppModel
    /// The Studio's settings, for its own folder picker; nil on a laptop.
    let host: HostSettings?

    private var sources: ProjectSourcesModel { model.projectSources }

    var body: some View {
        SettingsCard(title: "Project sources") {
            list
            if sources.isAdding {
                ProjectSourceAddPanel(model: model, host: host)
            } else {
                footer
            }
            if !sources.isAdding, let error = sources.submitError {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: error, color: Palette.danger)
            }
        }
        .onAppear(perform: sources.load)
    }

    @ViewBuilder private var list: some View {
        VStack(spacing: Metrics.xxs) {
            if let statuses = sources.shownStatuses {
                ForEach(statuses) { status in
                    ProjectSourceRow(model: model, status: status)
                }
                if statuses.isEmpty {
                    note("folder.badge.questionmark", "No sources yet: New Session has no projects to offer.")
                }
            } else {
                note("hourglass", "Asking the Studio for its project sources…")
            }
        }
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        SettingsNote(symbol: symbol, text: text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Metrics.md)
    }

    private var footer: some View {
        HStack {
            Text("Each folder inside a source becomes a project, git repository or not; or add one project on its own. Saved on the Studio as soon as you add or remove one.")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Metrics.md)
            Button(action: add) {
                PillLabel(title: "Add Project Source…", symbol: "plus", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
        }
    }

    func add() {
        sources.beginAdding()
    }
}

/// One source: its path, kind, and what it yields.
struct ProjectSourceRow: View {
    let model: AppModel
    let status: ProjectSourceStatus

    var body: some View {
        let line = Self.detail(status)
        HStack(spacing: Metrics.md) {
            Image(systemName: status.source.kind == .project ? "shippingbox.fill" : "folder.fill")
                .font(.system(size: 13))
                .foregroundStyle(Palette.accent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: status.source.path)
                    .font(Typography.mono)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: line.text)
                    .font(Typography.small)
                    .foregroundStyle(line.isProblem ? Palette.warning : Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Metrics.md)
            Button(action: remove) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Remove this source")
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 50)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
    }

    func remove() {
        model.removeProjectSource(status.source.path)
    }

    /// "Folder of projects · 2 levels · 12 projects (1 also in another source)", or what is wrong.
    static func detail(_ status: ProjectSourceStatus) -> (text: String, isProblem: Bool) {
        let kind = status.source.kind == .project
            ? "Single project"
            : "Folder of projects" + (status.source.depth > 1 ? " · \(status.source.depth) levels" : "")
        if let problem = status.problem { return ("\(kind) · \(problem)", true) }
        guard status.projectCount > 0 else { return ("\(kind) · No projects found", true) }
        let count = ProjectSourceAddPanel.projects(status.projectCount)
        let shared = status.sharedCount > 0 ? " (\(status.sharedCount) also in another source)" : ""
        return ("\(kind) · \(count)\(shared)", false)
    }
}
