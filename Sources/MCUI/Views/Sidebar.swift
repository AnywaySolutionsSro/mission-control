import MCProtocol
import SwiftUI

/// The floating Liquid Glass sidebar: areas, projects and the host connection.
struct Sidebar: View {
    let model: AppModel
    let hostLabel: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand
                .padding(.top, Metrics.xxl + Metrics.sm)
                .padding(.bottom, Metrics.xl)
            VStack(spacing: Metrics.xxs) {
                ForEach(AppArea.allCases) { area in
                    SidebarItem(
                        model: model,
                        area: area,
                        count: count(for: area),
                        isSelected: model.selection.area == area
                    )
                }
            }
            SectionLabel(title: "Projects")
                .padding(.horizontal, Metrics.md)
                .padding(.top, Metrics.xxl)
                .padding(.bottom, Metrics.sm)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.sidebarProjects) { project in
                        ProjectRow(project: project)
                        ForEach(project.sessions) { row in
                            SidebarSessionRow(model: model, row: row, isSelected: isSelected(row))
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            Spacer(minLength: Metrics.md)
            ConnectionView(state: model.connection, hostLabel: hostLabel)
        }
        .padding(Metrics.md)
        .frame(width: Metrics.sidebarWidth)
        .frame(maxHeight: .infinity)
        .mcGlass(in: RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous))
    }

    private var brand: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "scope")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text("AI Mission Control")
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
        }
        .padding(.horizontal, Metrics.md)
    }

    private func isSelected(_ row: SessionRowModel) -> Bool {
        model.selection.area == .sessions && model.selection.sessionId == row.id
    }

    private func count(for area: AppArea) -> Int {
        switch area {
        case .inbox: model.waitingCount
        case .sessions: model.sessions.count
        case .decided: model.decided.count
        }
    }
}

/// One area in the sidebar. The inbox count is the amber badge when anything waits.
struct SidebarItem: View {
    let model: AppModel
    let area: AppArea
    let count: Int
    let isSelected: Bool

    private var isSignal: Bool { area == .inbox && count > 0 }

    var body: some View {
        Button(action: select) {
            HStack(spacing: Metrics.md) {
                Image(systemName: area.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
                Text(verbatim: area.title)
                    .font(isSelected ? Typography.bodyEmphasis : Typography.body)
                    .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
                Spacer()
                badge
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var badge: some View {
        if isSignal {
            Text(verbatim: "\(count)")
                .font(Typography.chip)
                .foregroundStyle(Palette.primaryText)
                .padding(.horizontal, 7)
                .frame(minWidth: 20, minHeight: 20)
                .background(Palette.warning, in: Capsule())
        } else if count > 0 {
            Text(verbatim: "\(count)")
                .font(Typography.numeric)
                .foregroundStyle(isSelected ? Palette.accent : Palette.textTertiary)
        }
    }

    func select() {
        model.show(area)
    }
}

/// A project with an amber dot while one of its sessions waits on you.
struct ProjectRow: View {
    let project: SidebarProject

    var body: some View {
        HStack(spacing: Metrics.sm + 2) {
            Circle()
                .fill(project.isWaiting ? Palette.signal : Palette.textTertiary.opacity(0.5))
                .frame(width: Metrics.dotSize, height: Metrics.dotSize)
            Text(verbatim: project.name)
                .font(Typography.body)
                .foregroundStyle(project.isWaiting ? Palette.textPrimary : Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 28)
    }
}

/// A session under its project: status dot, name and agent. Opens it in the Sessions area.
struct SidebarSessionRow: View {
    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool

    var body: some View {
        Button(action: open) {
            HStack(spacing: Metrics.sm) {
                Circle()
                    .fill(Self.dotColor(for: row.status))
                    .frame(width: 5, height: 5)
                Text(verbatim: row.shortName)
                    .font(Typography.monoSmall)
                    .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Metrics.xs)
                AgentBadge(agent: row.agent)
            }
            .padding(.leading, Metrics.md + Metrics.dotSize + Metrics.sm + 2)
            .padding(.trailing, Metrics.sm)
            .frame(height: 26)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The status chip's colour as a dot: amber waits on you, blue works, red failed,
    /// green is done, idle stays quiet.
    static func dotColor(for status: SessionStatus) -> Color {
        switch status {
        case .waitingOnMe: Palette.signal
        case .errored: Palette.danger
        case .working: Palette.accent
        case .done: Palette.success
        case .idle, .unknown: Palette.textTertiary.opacity(0.5)
        }
    }

    func open() {
        model.openLiveView(sessionId: row.id)
    }
}
