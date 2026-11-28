import MCProtocol
import SwiftUI

/// A row on the sessions board.
struct SessionRow: View {
    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                HStack(spacing: Metrics.sm) {
                    ProjectBadge(logos: model.logos, projectPath: row.projectPath, name: row.projectName, size: 16)
                    Text(verbatim: row.name)
                        .font(Typography.monoSmall.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    AgentBadge(agent: row.agent)
                    PermissionBadge(mode: row.permissionMode)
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
                StatusChip(status: row.status)
            }
            .padding(Metrics.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                    .strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                Text(verbatim: row.task.isEmpty ? row.name : row.task)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                HStack(spacing: Metrics.xs + 2) {
                    StatusChip(status: row.status)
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
