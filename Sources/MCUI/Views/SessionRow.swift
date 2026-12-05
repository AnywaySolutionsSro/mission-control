import MCProtocol
import SwiftUI

/// A session in a list: a flat card of its own (a hairline, a faint fill), the selected one
/// tinted blue with an accent bar on its leading edge. Under a project header the project's
/// badge is left out (`showsProject`).
struct SessionRow: View {
    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool
    var showsProject = true
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
        Button(action: select) {
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                HStack(spacing: Metrics.sm) {
                    if showsProject {
                        ProjectBadge(logos: model.logos, projectPath: row.projectPath, name: row.projectName, size: 16)
                    }
                    Text(verbatim: row.name)
                        .font(SessionNameStyle.font(row, mono: Typography.monoSmall, text: Typography.secondary).weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    AgentBadge(agent: row.agent)
                    PermissionBadge(mode: row.permissionMode)
                    BySupervisorChip(model: model, sessionId: row.id)
                    Spacer(minLength: Metrics.sm)
                    AgeText(model: model, since: row.lastActivity)
                        .font(Typography.numeric)
                        .foregroundStyle(Palette.textTertiary)
                }
                if !row.task.isEmpty {
                    Text(verbatim: row.task)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                }
                StatusChip(row: row)
            }
            .padding(Metrics.md)
            .padding(.leading, isSelected ? 2 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Self.fill(isSelected: isSelected, isHovered: isHovered), in: shape)
            .overlay(shape.strokeBorder(Self.stroke(isSelected: isSelected), lineWidth: 1))
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(Palette.accent)
                    .frame(width: 3)
                    .padding(.vertical, Metrics.md)
                    .padding(.leading, 3)
                    .opacity(isSelected ? 1 : 0)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover(perform: hover)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu(menuItems: menu)
    }

    func menu() -> SessionContextMenu {
        SessionContextMenu(model: model, sessionId: row.id)
    }

    /// The card's fill: blue when selected, a touch brighter under the pointer.
    static func fill(isSelected: Bool, isHovered: Bool) -> Color {
        if isSelected { return Palette.accentSoft }
        return isHovered ? Palette.neutralSoft : Layers.panel
    }

    static func stroke(isSelected: Bool) -> Color {
        isSelected ? Palette.accent.opacity(0.45) : Palette.stroke
    }

    func hover(_ inside: Bool) {
        isHovered = inside
    }

    func select() {
        model.select(session: row.id)
    }
}

/// A compact tile in the inbox's session strip. Waiting sessions get an amber rim.
struct SessionTile: View {
    let model: AppModel
    let row: SessionRowModel

    private var isWaiting: Bool { row.status == .waitingOnMe }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                HStack(spacing: Metrics.sm) {
                    ProjectBadge(logos: model.logos, projectPath: row.projectPath, name: row.projectName, size: 16)
                    Text(verbatim: row.projectName)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Spacer(minLength: Metrics.xs)
                    AgeText(model: model, since: row.lastActivity)
                        .font(Typography.numeric)
                        .foregroundStyle(Palette.textTertiary)
                }
                Text(verbatim: row.title ?? (row.task.isEmpty ? row.name : row.task))
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                HStack(spacing: Metrics.xs + 2) {
                    StatusChip(row: row)
                    AgentBadge(agent: row.agent)
                }
            }
            .lineLimit(1)
            .padding(Metrics.md)
            .frame(width: Metrics.tileWidth, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                    .strokeBorder(isWaiting ? Palette.signal.opacity(0.35) : Palette.stroke, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func open() {
        model.openLiveView(sessionId: row.id)
    }
}
