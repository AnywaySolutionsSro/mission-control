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

/// The session header's name. With sibling sessions in its project it is a button that
/// drops down their list (a second way to switch, beside the sidebar and ⌘] / ⌘[).
struct SessionNameSwitcher: View {
    let model: AppModel
    let session: SessionRowModel
    let siblings: [SessionRowModel]
    @State private var isOpen = false

    var body: some View {
        if siblings.count > 1 {
            Button(action: toggle) {
                HStack(spacing: Metrics.xs + 1) {
                    name
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Self.help(count: siblings.count))
            .popover(isPresented: $isOpen, arrowEdge: .bottom, content: list)
        } else {
            name.help(session.name)
        }
    }

    private var name: some View {
        Text(verbatim: session.name)
            .font(Typography.mono.weight(.semibold))
            .foregroundStyle(Palette.textPrimary)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    func list() -> some View {
        SessionPeekList(
            model: model, projectPath: session.projectPath, title: session.projectName,
            rows: siblings, currentId: session.id, onPick: pick
        )
        .presentationBackground(Layers.sheet)
    }

    func toggle() {
        isOpen.toggle()
    }

    func pick(_ id: String) {
        isOpen = false
        model.switchToSession(id)
    }

    /// "Switch to another of this project's 3 sessions (⌘] / ⌘[)".
    static func help(count: Int) -> String {
        "Switch to another of this project's \(count) sessions (⌘] / ⌘[)"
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
                    .font(Typography.monoSmall)
                    .foregroundStyle(SidebarInk(rest: isCurrent ? Palette.textPrimary : Palette.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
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
