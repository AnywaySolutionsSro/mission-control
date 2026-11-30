import MCProtocol
import SwiftUI

/// A project's page: its sessions and the supervisor's summary on the left, the
/// supervisor's ideas and the discussion thread on the right. Drawn on flat layers.
struct ProjectPage: View {
    let model: AppModel
    let page: ProjectPageStore
    /// The host runs on this Mac (artifacts are revealed, not downloaded).
    let isLocal: Bool

    static let leftWidth: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xl) {
            ProjectHeader(model: model, page: page)
            HStack(alignment: .top, spacing: Metrics.lg) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Metrics.lg) {
                        ProjectLogoCard(model: model, page: page)
                        if model.isGitProject(page.projectPath) {
                            ProjectGitCard(model: model.git, projectPath: page.projectPath)
                        } else {
                            NoGitCard()
                        }
                        ProjectSessionsSection(model: model, isLocal: isLocal)
                        ProjectSummaryCard(model: model, page: page)
                    }
                }
                .scrollIndicators(.never)
                .frame(width: Self.leftWidth)
                ProjectSupervisorColumn(model: model, page: page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(Metrics.contentInset)
    }
}

/// Name, path and the supervisor's state, with a way back.
struct ProjectHeader: View {
    let model: AppModel
    let page: ProjectPageStore

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.lg) {
            ProjectBadge(logos: model.logos, projectPath: page.projectPath, name: page.name, size: 48)
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text(verbatim: page.name)
                    .font(Typography.display)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Text(verbatim: page.displayPath)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Metrics.lg)
            if let budget = page.budget {
                BudgetPill(budget: budget)
            }
            ProjectPortsButton(ports: model.ports, sessionIds: model.projectPageSessions.map(\.id))
            Button(action: mcpServers) {
                PillLabel(title: "MCP servers", symbol: "server.rack", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(model.mcpServersUnavailable != nil)
            .help(model.mcpServersUnavailable ?? "Add, edit, remove and sign in to this project's MCP servers")
            Button(action: close) {
                PillLabel(title: "Back", symbol: "chevron.left", key: "esc")
            }
            .buttonStyle(PillStyle(kind: .outline))
            .help("Leave the project page (Escape)")
        }
    }

    func close() {
        model.closeProjectPage()
    }

    func mcpServers() {
        model.openMcpServers(projectPath: page.projectPath)
    }
}

/// "Supervisor · Active", "Limited · $162 of $200", "Stopped", or "Not configured" with a
/// way into Settings. The reason is the tooltip.
struct BudgetPill: View {
    let budget: BudgetPillModel

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Chip(text: "Supervisor · " + budget.label, tone: Self.tone(budget.tone))
                .help(budget.reason)
            if budget.state == .notConfigured {
                SettingsLink {
                    Text("Set up in Settings")
                        .font(Typography.small.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .frame(height: Metrics.pillHeight)
    }

    static func tone(_ tone: BudgetPillModel.Tone) -> ChipTone {
        switch tone {
        case .success: .success
        case .warning: .signal
        case .neutral: .neutral
        case .danger: .danger
        }
    }
}

/// The dev servers of the project's sessions, once it has any session.
struct ProjectPortsButton: View {
    let ports: PortsModel
    let sessionIds: [String]

    var body: some View {
        if !sessionIds.isEmpty {
            // A new button per set of sessions, so what it watches follows them.
            PortsButton(ports: ports, sessionIds: sessionIds)
                .id(sessionIds)
                .fixedSize()
        }
    }
}

/// The project's sessions: the board's rows, `j`/`k` to move, Open (or `o`) to watch one.
struct ProjectSessionsSection: View {
    let model: AppModel
    let isLocal: Bool

    var body: some View {
        let rows = model.projectPageSessions
        VStack(alignment: .leading, spacing: Metrics.xs) {
            SectionLabel(title: "Sessions")
                .padding(.horizontal, Metrics.md)
                .padding(.bottom, Metrics.xs)
            if rows.isEmpty {
                Text("No sessions in this project. Start one with New session (⌘N).")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .padding(Metrics.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(rows) { row in
                ProjectSessionRow(model: model, row: row, isSelected: row.id == model.selection.sessionId, isLocal: isLocal)
            }
        }
        .padding(Metrics.sm)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    }
}

/// A session row with an Open button beside it, and its changes and artifacts below.
struct ProjectSessionRow: View {
    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool
    let isLocal: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(spacing: Metrics.xs) {
                SessionRow(model: model, row: row, isSelected: isSelected)
                Button(action: open) {
                    Text("Open")
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .help("Watch this session live")
            }
            HStack(spacing: Metrics.sm) {
                ReviewChangesButton(model: model, sessionId: row.id)
                ArtifactsButton(model: model, sessionId: row.id, projectName: row.projectName, isLocal: isLocal)
            }
            .padding(.leading, Metrics.md)
            .padding(.bottom, Metrics.xs)
        }
    }

    func open() {
        model.openLiveView(sessionId: row.id)
    }
}

/// The supervisor's summary of the project, as of a commit and a time, with Refresh.
struct ProjectSummaryCard: View {
    let model: AppModel
    let page: ProjectPageStore

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack(spacing: Metrics.sm) {
                SectionLabel(title: "Summary")
                Spacer(minLength: Metrics.sm)
                if page.busy {
                    ProgressView().controlSize(.small)
                }
                Button(action: refresh) {
                    PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .disabled(!model.canRefreshProject)
            }
            content
        }
        .padding(Metrics.lg)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    }

    @ViewBuilder private var content: some View {
        if let summary = page.summary {
            Text(verbatim: Self.asOf(summary, now: model.now))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
            ProjectMarkdown(text: summary.body, font: Typography.secondary, color: Palette.textPrimary, rendersMarkdown: true)
        } else {
            Text(verbatim: Self.placeholder(page))
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
        }
    }

    func refresh() {
        model.refreshProjectSummary()
    }

    static func asOf(_ summary: SummaryCardModel, now: Date) -> String {
        let age = Age.format(from: summary.generatedAt, to: now)
        let when = age == "now" ? "just now" : age + " ago"
        return summary.sha.map { "As of " + $0 + " · " + when } ?? "As of " + when
    }

    static func placeholder(_ page: ProjectPageStore) -> String {
        if page.isNotConfigured {
            return "The supervisor writes a summary of this project once it is set up."
        }
        if !page.hasLoaded {
            return "Loading the supervisor’s summary…"
        }
        return page.busy ? "The supervisor is writing a summary…" : "No summary yet. Refresh asks the supervisor for one."
    }
}
