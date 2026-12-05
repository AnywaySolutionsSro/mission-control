import MCProtocol
import SwiftUI

/// The floating sidebar, a flat layer: areas, projects and the host connection. Projects
/// only, except the current one, which lists its sessions (tiles in the rail); hovering
/// any other project shows its sessions in a popover to jump to.
///
/// Its content is always laid out at the full width and clipped to the current one, so
/// nothing wraps or squeezes while it expands: the icon column stays put, the labels fade.
struct Sidebar: View {
    let model: AppModel
    let hostLabel: String
    let layout: SidebarLayout
    /// The app's settings, for the theme switch; nil (a bare model, as in most tests) has none.
    var settings: AppSettings?
    /// Which project's sessions popover is open.
    @State private var peek = SidebarPeek()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.sidebar)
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
                projects(expanded: expanded)
            }
            .scrollIndicators(.never)
            Spacer(minLength: Metrics.md)
            SidebarUsageMeter(model: model, isExpanded: expanded)
            if let settings {
                SidebarThemeSwitch(settings: settings, isExpanded: expanded)
            }
            // Only while the laptop's app lock is offered: on the Studio, or with the lock off, none.
            if model.canLockApp {
                SidebarLockButton(model: model, isExpanded: expanded)
            }
            SidebarPinButton(layout: layout)
                .padding(.bottom, Metrics.sm)
            // The round trip changes with every heartbeat: only the tile reads it.
            ObservationScope {
                SidebarConnection(state: model.connection, hostLabel: hostLabel, isExpanded: expanded, latency: model.latency)
            }
        }
        .padding(Metrics.md)
        .frame(width: Metrics.sidebarWidth, alignment: .leading)
        .frame(width: layout.width, alignment: .leading)
        .frame(maxHeight: .infinity)
        .clipShape(shape)
        // Over the content, a near-opaque backing keeps the labels legible.
        .background(layout.isOverlaying ? Layers.sheet : .clear, in: shape)
        .flatLayer(shape, fill: Layers.rail)
        // Only while it overlays: a clear shadow is still a blurred layer, drawn again at
        // every width while the sidebar pins or unpins (LOOP1).
        .shadow(color: .black.opacity(layout.isOverlaying ? 0.28 : 0), radius: layout.isOverlaying ? 22 : 0, x: layout.isOverlaying ? 6 : 0)
        .contentShape(shape)
        // A click in the sidebar closes what is open over the session (the palette, the
        // shortcut overlay): focus returns where it was, then the click does its own work.
        .simultaneousGesture(TapGesture().onEnded(model.sidebarClicked))
        .onHover(perform: layout.setPointerInside)
        .animation(Motion.sidebar(reduceMotion: reduceMotion), value: expanded)
        // Pinning changes only the sidebar's own backing and pin; the content beside it
        // slides by itself (`RootView`).
        .animation(Motion.sidebar(reduceMotion: reduceMotion), value: layout.isPinned)
    }

    private func brand(expanded: Bool) -> some View {
        HStack(spacing: Metrics.sm) {
            BrandMark()
                .frame(width: 16, height: 16)
                .foregroundStyle(Palette.accent)
                .frame(width: Metrics.sidebarIconWidth)
            Text("Octopod")
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .fixedSize()
                .opacity(expanded ? 1 : 0)
        }
        .padding(.horizontal, Metrics.md)
        .help("Octopod")
    }

    /// Projects only, one line each; the current one (its page or one of its sessions on
    /// screen) opens to list its sessions, which slide in and out with the selection.
    private func projects(expanded: Bool) -> some View {
        let current = model.currentProjectPath
        return VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(model.sidebarProjects) { project in
                let isCurrent = project.id == current
                ProjectRow(
                    model: model,
                    project: project,
                    isSelected: model.selection.projectPath == project.id,
                    isExpanded: expanded,
                    isCurrent: isCurrent,
                    peek: peek,
                    layout: layout
                )
                if isCurrent, !project.sessions.isEmpty {
                    SidebarProjectSessions(model: model, rows: project.sessions, isExpanded: expanded)
                        .transition(.opacity)
                }
            }
        }
        .animation(Motion.sidebar(reduceMotion: reduceMotion), value: current)
    }

    /// "Projects", or a short rule in the rail.
    private func projectsHeader(expanded: Bool) -> some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                SectionLabel(title: "Projects")
                Spacer(minLength: Metrics.sm)
                ProjectSuggestionsButton(model: model)
                AddProjectSourceButton(model: model, style: .icon)
            }
            .padding(.leading, Metrics.md)
            .padding(.trailing, Metrics.xs)
            .opacity(expanded ? 1 : 0)
            .allowsHitTesting(expanded)
            Capsule()
                .fill(Palette.strokeStrong)
                .frame(width: Metrics.lg + Metrics.xs, height: 1)
                .frame(width: Metrics.sidebarRailItem)
                .opacity(expanded ? 0 : 1)
        }
        .padding(.top, Metrics.xxl)
        .padding(.bottom, Metrics.sm)
    }

    private func count(for area: AppArea) -> Int {
        Self.count(for: area, model: model)
    }

    /// The badge's number: Home counts the suggestions, quietly (spec §17.3).
    static func count(for area: AppArea, model: AppModel) -> Int {
        switch area {
        case .home: model.suggestions.badgeCount
        case .inbox: model.attention.unseenCount
        case .sessions: model.sessions.count
        case .decided: model.decidedRows.count
        case .supervisor, .dashboard: 0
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

/// A project: its logo (or monogram), its name, an amber dot while one of its sessions
/// waits on you, and how many sessions are live. In the rail only the logo shows, the dot
/// on its corner. Opens the project's page, where its sessions are.
struct ProjectRow: View {
    static let height: CGFloat = 34
    static let badgeSize: CGFloat = 24

    let model: AppModel
    let project: SidebarProject
    let isSelected: Bool
    let isExpanded: Bool
    /// Its page or one of its sessions is on screen: its sessions are listed beneath it.
    var isCurrent = false
    /// The sessions popover; nil (a bare row) has none.
    var peek: SidebarPeek?
    var layout: SidebarLayout?

    var body: some View {
        Button(action: open) {
            label
        }
        .buttonStyle(SidebarHoverStyle(
            target: .project(project.id),
            highlight: .row(isSelected: isSelected, isExpanded: isExpanded)
        ))
        .help(Self.tooltip(for: project))
        .accessibilityLabel(Text(verbatim: Self.tooltip(for: project)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover(perform: hovered)
        .popover(isPresented: isPeeking, arrowEdge: .trailing, content: peekList)
    }

    /// A popover only says something new: in the rail, or for a project not already open
    /// beneath its row.
    var canPeek: Bool {
        !project.sessions.isEmpty && (!isExpanded || !isCurrent)
    }

    func hovered(_ inside: Bool) {
        guard let peek, canPeek || !inside else { return }
        peek.hoverRow(project.id, inside: inside)
    }

    var isPeeking: Binding<Bool> {
        Binding(
            get: { [peek, project, canPeek] in canPeek && peek?.projectPath == project.id },
            set: { [peek, project] shown in
                if !shown, peek?.projectPath == project.id { peek?.dismiss() }
            }
        )
    }

    func peekList() -> some View {
        SessionPeekList(
            model: model, projectPath: project.id, title: project.name, rows: project.sessions,
            currentId: model.isShowingSession ? model.selection.sessionId : nil, onPick: pick
        )
        .onHover(perform: peekHovered)
        .onDisappear(perform: peekGone)
        .presentationBackground(Layers.sheet)
    }

    func peekHovered(_ inside: Bool) {
        peek?.hoverPopover(inside)
        layout?.setPeekHovered(inside)
    }

    /// Closed with the pointer on it: no exit arrives, so the sidebar must not wait for one.
    func peekGone() {
        layout?.setPeekHovered(false)
    }

    func pick(_ id: String) {
        peek?.dismiss()
        model.switchToSession(id)
    }

    /// The logo keeps its place in the icon column; everything beside it fades with the rail.
    private var label: some View {
        HStack(spacing: Metrics.sm + 2) {
            ProjectBadge(logos: model.logos, projectPath: project.id, name: project.name, size: Self.badgeSize)
                .overlay(alignment: .topTrailing) {
                    waitingDot(size: 8)
                        .overlay(Circle().strokeBorder(Palette.canvas, lineWidth: 1.5))
                        .offset(x: 3, y: -3)
                        .opacity(isExpanded ? 0 : 1)
                }
            Group {
                Text(verbatim: project.name)
                    .font(isSelected ? Typography.bodyEmphasis : Typography.body)
                    .foregroundStyle(SidebarInk(rest: project.isWaiting || isSelected ? Palette.textPrimary : Palette.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Metrics.xs)
                waitingDot(size: Metrics.dotSize)
                if project.liveCount > 0 {
                    Text(verbatim: "\(project.liveCount)")
                        .font(Typography.numeric)
                        .foregroundStyle(isSelected ? Palette.accent : Palette.textTertiary)
                }
            }
            .opacity(isExpanded ? 1 : 0)
        }
        .padding(.leading, (Metrics.sidebarRailItem - Self.badgeSize) / 2)
        .padding(.trailing, Metrics.md)
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
    }

    @ViewBuilder private func waitingDot(size: CGFloat) -> some View {
        if project.isWaiting {
            Circle()
                .fill(Palette.signal)
                .frame(width: size, height: size)
        }
    }

    /// "atelier · 2 sessions · needs you".
    static func tooltip(for project: SidebarProject) -> String {
        let count = project.liveCount == 1 ? "1 session" : "\(project.liveCount) sessions"
        return project.name + " · " + count + (project.isWaiting ? " · needs you" : "")
    }

    func open() {
        model.openProject(project.id)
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
