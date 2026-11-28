import MCProtocol
import SwiftUI

/// A project's sessions to jump to: in the popover beside a project in the sidebar, and
/// under the session header's name. Flat: a solid sheet, no material.
struct SessionPeekList: View {
    static let width: CGFloat = 300

    let model: AppModel
    let projectPath: String
    let title: String
    let rows: [SessionRowModel]
    /// The open session, marked; nil when none of these is open.
    let currentId: String?
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                ProjectBadge(logos: model.logos, projectPath: projectPath, name: title, size: 16)
                Text(verbatim: title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Metrics.sm)
                Text(verbatim: Self.count(rows.count))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
            .padding(.horizontal, Metrics.sm)
            .padding(.bottom, Metrics.xs)
            ForEach(rows) { row in
                SessionPeekRow(row: row, isCurrent: row.id == currentId, onPick: onPick)
            }
        }
        .padding(Metrics.sm)
        .frame(width: Self.width, alignment: .leading)
        .background(Layers.sheet)
    }

    /// "1 session", "3 sessions".
    static func count(_ count: Int) -> String {
        count == 1 ? "1 session" : "\(count) sessions"
    }
}

/// One session in the list: dot, name, status chip and agent. Opens it.
struct SessionPeekRow: View {
    let row: SessionRowModel
    let isCurrent: Bool
    let onPick: (String) -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: Metrics.sm) {
                Circle()
                    .fill(SidebarSessionLook.dot(for: row))
                    .frame(width: Metrics.dotSize, height: Metrics.dotSize)
                Text(verbatim: row.shortName)
                    .font(SessionNameStyle.font(row, mono: Typography.monoSmall, text: Typography.small))
                    .foregroundStyle(SidebarInk(rest: isCurrent ? Palette.textPrimary : Palette.textSecondary))
                    .lineLimit(1)
                    .truncationMode(SessionNameStyle.truncation(row))
                Spacer(minLength: Metrics.xs)
                StatusChip(row: row).fixedSize()
                AgentBadge(agent: row.agent)
            }
            .padding(.horizontal, Metrics.sm)
            .frame(height: 30)
        }
        .buttonStyle(SidebarHoverStyle(target: .session(row.id), highlight: .row(isSelected: isCurrent, isExpanded: true)))
        .help(SidebarSessionLook.tooltip(for: row))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    func pick() {
        onPick(row.id)
    }
}
