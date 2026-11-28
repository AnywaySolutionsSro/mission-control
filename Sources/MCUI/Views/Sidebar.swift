import MCProtocol
import SwiftUI

/// The floating sidebar, a flat layer: areas, projects and the host connection.
///
/// Its content is always laid out at the full width and clipped to the current one, so
/// nothing wraps or squeezes while it expands: the icon column stays put, the labels fade.
struct Sidebar: View {
    let model: AppModel
    let hostLabel: String
    let layout: SidebarLayout
    /// The app's settings, for the theme switch; nil (a bare model, as in most tests) has none.
    var settings: AppSettings?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let expanded = layout.isExpanded
        let shape = RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            brand(expanded: expanded)
                .padding(.top, Metrics.xxl + Metrics.sm)
                .padding(.bottom, Metrics.xl)
            VStack(spacing: Metrics.xxs) {
                ForEach(AppArea.allCases) { area in
                    SidebarItem(
                        model: model,
                        area: area,
                        count: count(for: area),
                        isSelected: model.selection.area == area && !model.isShowingProject,
                        isExpanded: expanded
                    )
                }
            }
            projectsHeader(expanded: expanded)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.sidebarProjects) { project in
                        ProjectRow(
                            model: model,
                            project: project,
                            isSelected: model.selection.projectPath == project.id,
                            isExpanded: expanded
                        )
                        ForEach(project.sessions) { row in
                            SidebarSessionRow(model: model, row: row, isSelected: isSelected(row), isExpanded: expanded)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            Spacer(minLength: Metrics.md)
            SidebarUsageMeter(model: model, isExpanded: expanded)
            if let settings {
                SidebarThemeSwitch(settings: settings, isExpanded: expanded)
            }
            SidebarPinButton(layout: layout)
                .padding(.bottom, Metrics.sm)
            SidebarConnection(state: model.connection, hostLabel: hostLabel, isExpanded: expanded, latency: model.latency)
        }
        .padding(Metrics.md)
        .frame(width: Metrics.sidebarWidth, alignment: .leading)
        .frame(width: layout.width, alignment: .leading)
        .frame(maxHeight: .infinity)
        .clipShape(shape)
        // Over the content, a near-opaque backing keeps the labels legible.
        .background(layout.isOverlaying ? Layers.sheet : .clear, in: shape)
        .flatLayer(shape, fill: Layers.rail)
        .shadow(color: .black.opacity(layout.isOverlaying ? 0.28 : 0), radius: 22, x: 6)
        .contentShape(shape)
        .onHover(perform: layout.setPointerInside)
        .animation(Motion.sidebar(reduceMotion: reduceMotion), value: expanded)
    }

    private func brand(expanded: Bool) -> some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "scope")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Palette.accent)
                .frame(width: Metrics.sidebarIconWidth)
            Text("AI Mission Control")
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .fixedSize()
                .opacity(expanded ? 1 : 0)
        }
        .padding(.horizontal, Metrics.md)
        .help("AI Mission Control")
    }

    /// "Projects", or a short rule in the rail.
    private func projectsHeader(expanded: Bool) -> some View {
        ZStack(alignment: .leading) {
            SectionLabel(title: "Projects")
                .padding(.horizontal, Metrics.md)
                .opacity(expanded ? 1 : 0)
            Capsule()
                .fill(Palette.strokeStrong)
                .frame(width: Metrics.lg + Metrics.xs, height: 1)
                .frame(width: Metrics.sidebarRailItem)
                .opacity(expanded ? 0 : 1)
        }
        .padding(.top, Metrics.xxl)
        .padding(.bottom, Metrics.sm)
    }

    private func isSelected(_ row: SessionRowModel) -> Bool {
        model.selection.area == .sessions && !model.isShowingProject && model.selection.sessionId == row.id
    }

    private func count(for area: AppArea) -> Int {
        switch area {
        case .home: 0
        case .inbox: model.attention.unseenCount
        case .sessions: model.sessions.count
        case .decided: model.decided.count
        case .dashboard: 0
        }
    }
}

/// One area in the sidebar. The inbox count is the amber badge when anything waits; in
/// the rail the count sits on the icon's corner.
struct SidebarItem: View {
    let model: AppModel
    let area: AppArea
    let count: Int
    let isSelected: Bool
    let isExpanded: Bool

    private var isSignal: Bool { area == .inbox && count > 0 }

    var body: some View {
        Button(action: select) {
            HStack(spacing: Metrics.md) {
                Image(systemName: area.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: Metrics.sidebarIconWidth)
                    .foregroundStyle(isSelected ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(SidebarInk(rest: Palette.textSecondary)))
                    .overlay(alignment: .topTrailing) {
                        railBadge
                            .fixedSize()
                            .offset(x: 9, y: -9)
                            .opacity(isExpanded ? 0 : 1)
                    }
                Text(verbatim: area.title)
                    .font(isSelected ? Typography.bodyEmphasis : Typography.body)
                    .foregroundStyle(SidebarInk(rest: isSelected ? Palette.textPrimary : Palette.textSecondary))
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(isExpanded ? 1 : 0)
                Spacer()
                badge
                    .opacity(isExpanded ? 1 : 0)
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
        }
        .buttonStyle(SidebarHoverStyle(
            target: .area(area),
            highlight: .row(isSelected: isSelected, isExpanded: isExpanded)
        ))
        .help(area.title)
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

    /// The rail's corner badge: amber while anything waits, otherwise a quiet count.
    @ViewBuilder private var railBadge: some View {
        if isSignal {
            Text(verbatim: "\(count)")
                .font(Typography.railBadge)
                .foregroundStyle(Palette.primaryText)
                .padding(.horizontal, Metrics.xs)
                .frame(minWidth: 16, minHeight: 16)
                .background(Palette.warning, in: Capsule())
        } else if count > 0 {
            Text(verbatim: "\(count)")
                .font(Typography.railBadge)
                .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
                .padding(.horizontal, Metrics.xs)
                .frame(minWidth: 16, minHeight: 16)
                .background(Palette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
        }
    }

    func select() {
        model.show(area)
    }
}

/// A project with an amber dot while one of its sessions waits on you. In the rail it is
/// a small section mark (its initial), so it never reads as one of the session tiles below.
/// Opens the project's page.
struct ProjectRow: View {
    static let height: CGFloat = 26

    let model: AppModel
    let project: SidebarProject
    let isSelected: Bool
    let isExpanded: Bool

    var body: some View {
        Button(action: open) {
            label
        }
        .buttonStyle(SidebarHoverStyle(
            target: .project(project.id),
            highlight: .row(isSelected: isSelected, isExpanded: isExpanded)
        ))
        .help(project.name)
    }

    private var label: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: Metrics.sm + 2) {
                Circle()
                    .fill(project.isWaiting ? Palette.signal : Palette.textTertiary.opacity(0.5))
                    .frame(width: Metrics.dotSize, height: Metrics.dotSize)
                Text(verbatim: project.name)
                    .font(Typography.body)
                    .foregroundStyle(SidebarInk(rest: project.isWaiting || isSelected ? Palette.textPrimary : Palette.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, Metrics.md)
            .opacity(isExpanded ? 1 : 0)
            ProjectMonogram(project: project)
                .frame(width: Metrics.sidebarRailItem)
                .opacity(isExpanded ? 0 : 1)
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
    }

    func open() {
        model.openProject(project.id)
    }
}

/// A project in the rail: its initial as a quiet, tracked section mark.
struct ProjectMonogram: View {
    let project: SidebarProject

    var body: some View {
        Text(verbatim: Self.initial(of: project.name))
            .font(Typography.section)
            .tracking(Typography.sectionTracking)
            .foregroundStyle(SidebarInk(rest: Palette.textTertiary, hovered: Palette.textSecondary))
    }

    /// The project's first letter, upper-cased, or a dot for a nameless one.
    static func initial(of name: String) -> String {
        name.first.map { String($0).uppercased() } ?? "·"
    }
}

/// A session under its project: status dot, name and agent. Opens it in the Sessions area.
/// In the rail it is its `SessionRailTile`, so the rail doubles as the quick session switcher.
struct SidebarSessionRow: View {
    static let height: CGFloat = 32

    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool
    let isExpanded: Bool

    var body: some View {
        Button(action: open) {
            ZStack(alignment: .leading) {
                HStack(spacing: Metrics.sm) {
                    Circle()
                        .fill(Self.dotColor(for: row.status))
                        .frame(width: 5, height: 5)
                    Text(verbatim: row.shortName)
                        .font(Typography.monoSmall)
                        .foregroundStyle(SidebarInk(rest: isSelected ? Palette.textPrimary : Palette.textSecondary))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: Metrics.xs)
                    PermissionBadge(mode: row.permissionMode)
                    AgentBadge(agent: row.agent)
                }
                .padding(.leading, Metrics.md + Metrics.dotSize + Metrics.sm + 2)
                .padding(.trailing, Metrics.sm)
                .opacity(isExpanded ? 1 : 0)
                SessionRailTile(row: row, isSelected: isSelected)
                    .frame(width: Metrics.sidebarRailItem)
                    .opacity(isExpanded ? 0 : 1)
            }
            .frame(height: Self.height)
        }
        .buttonStyle(SidebarHoverStyle(
            target: .session(row.id),
            highlight: .row(isSelected: isSelected, isExpanded: isExpanded)
        ))
        .help(SessionRailTile.tooltip(for: row))
        .accessibilityLabel(Text(verbatim: SessionRailTile.tooltip(for: row)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The status chip's colour as a dot: amber waits on you, blue works, red failed,
    /// green is done, idle stays quiet.
    static func dotColor(for status: SessionStatus) -> Color {
        switch status {
        case .waitingOnMe, .interrupted: Palette.signal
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

/// Keeps the sidebar open (pinned) or lets it collapse to the rail again.
struct SidebarPinButton: View {
    let layout: SidebarLayout

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Metrics.md) {
                Image(systemName: layout.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .rotationEffect(.degrees(layout.isPinned ? 0 : 45))
                    .frame(width: Metrics.sidebarIconWidth)
                    .foregroundStyle(layout.isPinned ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(SidebarInk(rest: Palette.textTertiary)))
                Text(verbatim: "Keep sidebar open")
                    .font(Typography.small)
                    .foregroundStyle(SidebarInk(rest: layout.isPinned ? Palette.textSecondary : Palette.textTertiary))
                    .lineLimit(1)
                    .fixedSize()
                    .opacity(layout.isExpanded ? 1 : 0)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 30)
        }
        .buttonStyle(SidebarHoverStyle(target: .pin, highlight: .row(isSelected: false, isExpanded: layout.isExpanded)))
        .help(Self.help(isPinned: layout.isPinned))
    }

    static func help(isPinned: Bool) -> String {
        isPinned ? "Let the sidebar collapse (⌃⌘S)" : "Keep the sidebar open (⌃⌘S)"
    }

    func toggle() {
        layout.togglePin()
    }
}

/// The host status at the bottom: the full tile, or its dot in the rail.
struct SidebarConnection: View {
    let state: ConnectionState
    let hostLabel: String
    let isExpanded: Bool
    var latency: Duration?

    var body: some View {
        let description = ConnectionDescription.describe(state)
        let tile = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
        ZStack(alignment: .bottomLeading) {
            ConnectionView(state: state, hostLabel: hostLabel, latency: latency)
                .overlay(SidebarHoverWash(cornerRadius: Metrics.tileRadius))
                .opacity(isExpanded ? 1 : 0)
            Circle()
                .fill(description.tone.color)
                .frame(width: 8, height: 8)
                .frame(width: Metrics.sidebarRailItem, height: Metrics.sidebarRailItem)
                .background(description.tone.soft, in: tile)
                .overlay(tile.strokeBorder(description.tone.color.opacity(0.25), lineWidth: 1))
                .overlay(SidebarHoverWash(cornerRadius: Metrics.tileRadius))
                .opacity(isExpanded ? 0 : 1)
        }
        .sidebarHover(.connection)
        .help("\(hostLabel) · \(description.status)")
    }
}
