import MCProtocol
import SwiftUI

/// The numbers at the top of Home, then the link to the host.
struct HomeStatsRow: View {
    let model: AppModel
    let stats: [HomeStat]
    let hostLabel: String

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            ForEach(stats) { stat in
                HomeStatTile(stat: stat)
            }
            ConnectionView(state: model.connection, hostLabel: hostLabel, latency: model.latency)
                .fixedSize()
        }
    }
}

/// One number and what it counts, on a flat tile.
struct HomeStatTile: View {
    let stat: HomeStat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            Text(verbatim: stat.value)
                .font(Typography.display)
                .foregroundStyle(Self.color(stat.tone))
            Text(verbatim: stat.title)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
        }
        .lineLimit(1)
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    static func color(_ tone: HomeStat.Tone) -> Color {
        switch tone {
        case .calm: Palette.textPrimary
        case .signal: Palette.warning
        case .accent: Palette.accent
        }
    }
}

/// "Needs you": the approval and question cards, answerable here as in the inbox, and a
/// pointer to the inbox for everything else that wants attention.
struct HomeNeedsYou: View {
    @Bindable var model: AppModel

    var body: some View {
        let cards = model.cards
        let selectedId = model.selectedCard?.id
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                SectionLabel(title: "Needs you")
                Spacer(minLength: Metrics.sm)
                if !model.attention.others.isEmpty {
                    Button(action: openInbox) {
                        PillLabel(title: Self.othersTitle(model.attention.others.count), symbol: "tray.full", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .quiet))
                }
            }
            if cards.isEmpty {
                Text(verbatim: "Nothing is waiting on you.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
            }
            ForEach(cards) { card in
                if let question = card.question {
                    QuestionCardView(model: model, card: card, question: question, showsSource: true, isSelected: card.id == selectedId)
                } else {
                    DecisionCard(
                        model: model, card: card, isSelected: card.id == selectedId,
                        isReplying: model.isReplying && card.id == selectedId, canDecide: model.canDecide)
                }
            }
        }
    }

    /// "2 more in the Inbox".
    static func othersTitle(_ count: Int) -> String {
        "\(count) more in the Inbox"
    }

    func openInbox() {
        model.show(.inbox)
    }
}

/// The sessions by project: status, name, the latest line and how long ago. A click opens one.
struct HomeSessionsCard: View {
    let model: AppModel
    let groups: [HomeSessionGroup]

    var body: some View {
        DashboardCard(title: "Sessions", note: nil) {
            if groups.isEmpty {
                Text(verbatim: model.sessions.isEmpty ? "No sessions running. ⌘N starts one." : "No sessions match your search.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
            }
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: Metrics.xxs) {
                    Text(verbatim: group.name)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    ForEach(group.sessions) { line in
                        HomeSessionLineView(model: model, line: line)
                    }
                }
            }
        }
    }
}

struct HomeSessionLineView: View {
    let model: AppModel
    let line: HomeSessionLine

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
                StatusChip(status: line.row.status)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: line.row.shortName)
                        .font(Typography.monoSmall.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: line.activity)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
                Spacer(minLength: Metrics.sm)
                AgeText(model: model, since: line.row.lastActivity)
                    .font(Typography.numeric)
                    .foregroundStyle(Palette.textTertiary)
            }
            .lineLimit(1)
            .padding(.vertical, Metrics.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this session")
    }

    func open() {
        model.openLiveView(sessionId: line.row.id)
    }
}

/// The projects: a logo (or monogram), the name, sessions, Git and ports. A click on the
/// name opens the project page.
struct HomeProjectsCard: View {
    let model: AppModel
    let rows: [HomeProjectRow]
    let logo: (String) -> Image?

    var body: some View {
        DashboardCard(title: "Projects", note: nil) {
            if rows.isEmpty {
                Text(verbatim: "No projects yet. Projects in your folders show here.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
            }
            ForEach(rows) { row in
                HomeProjectRowView(model: model, row: row, logo: logo(row.id))
            }
        }
    }
}

struct HomeProjectRowView: View {
    let model: AppModel
    let row: HomeProjectRow
    let logo: Image?

    var body: some View {
        HStack(spacing: Metrics.sm + 2) {
            HomeProjectLogo(name: row.name, logo: logo, isWaiting: row.isWaiting)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.name)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: row.sessionsLabel)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the project page")
            Spacer(minLength: Metrics.sm)
            HomeProjectGit(model: model.git, projectPath: row.id)
            if !row.sessionIds.isEmpty {
                PortsButton(ports: model.ports, sessionIds: row.sessionIds)
                    .id(row.sessionIds)
                    .fixedSize()
            }
        }
        .padding(.vertical, Metrics.xxs)
    }

    func open() {
        model.openProject(row.id)
    }
}

/// The project's logo when one is set (the slot project logos fill), else its initial.
struct HomeProjectLogo: View {
    static let size: CGFloat = 26

    let name: String
    let logo: Image?
    let isWaiting: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if let logo {
                logo.resizable().scaledToFill()
            } else {
                Text(verbatim: Self.monogram(name))
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.accent)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .background(Palette.accentSoft, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(isWaiting ? Palette.signal : Palette.stroke, lineWidth: 1))
    }

    static func monogram(_ name: String) -> String {
        name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "•"
    }
}

/// A project's branch and sync as Home shows it, kept fresh while on screen.
struct HomeProjectGit: View {
    let model: GitPanelModel
    let projectPath: String

    var body: some View {
        HStack(spacing: Metrics.xs) {
            if let info = model.info[.project(path: projectPath)] {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 9, weight: .bold))
                Text(verbatim: GitStyle.branchLabel(info))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let sync = GitStyle.sync(ahead: info.ahead, behind: info.behind) {
                    Text(verbatim: sync).fixedSize()
                }
            }
        }
        .frame(maxWidth: 200, alignment: .trailing)
        .font(Typography.small.weight(.semibold))
        .foregroundStyle(Palette.textSecondary)
        .modifier(GitRefresh(model: model, target: .project(path: projectPath)))
    }
}
