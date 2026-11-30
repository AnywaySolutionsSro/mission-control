import MCProtocol
import SwiftUI

/// The Dashboard (⌘5): usage limits, the Studio's health and what each session uses,
/// on flat cards. The host samples health only while this shows.
struct DashboardView: View {
    @Bindable var model: AppModel

    var body: some View {
        let dashboard = model.dashboard
        VStack(alignment: .leading, spacing: Metrics.xl) {
            AreaHeader(model: model, title: "Dashboard") {
                Text(verbatim: dashboard.healthFacts)
                    .foregroundStyle(dashboard.healthIsStale ? Palette.warning : Palette.textSecondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.lg) {
                    HStack(alignment: .top, spacing: Metrics.lg) {
                        DashboardCard(title: "Usage", note: nil) {
                            VStack(alignment: .leading, spacing: Metrics.md) {
                                MeterList(meters: dashboard.usage)
                                UsageRefreshButton(model: model)
                            }
                        }
                        DashboardCard(title: "Studio health", note: dashboard.healthIsStale ? "stale" : nil) {
                            MeterList(meters: dashboard.health)
                        }
                    }
                    DashboardCard(title: "Sessions", note: DashboardModel.costNote) {
                        SessionLoadList(rows: dashboard.sessions)
                    }
                    HousekeepingCard(model: model)
                }
            }
            .scrollIndicators(.never)
        }
        .padding(Metrics.contentInset)
    }
}

/// A flat card: a section label, an optional note on the right, and its content.
struct DashboardCard<Content: View>: View {
    let title: String
    let note: String?
    @ViewBuilder let content: Content
    @Environment(\.cardsAreBorderless) private var borderless

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                SectionLabel(title: title)
                Spacer(minLength: Metrics.sm)
                if let note {
                    Text(verbatim: note)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            content
        }
        .modifier(CardFrame(padding: Metrics.cardPadding, borderless: borderless))
    }
}

extension EnvironmentValues {
    /// Cards inside a layer that draws its own frame (a column over the Supervisor page's
    /// thread) draw no background or border of their own, and only a small inset.
    @Entry var cardsAreBorderless = false
}

/// A card's inset, background and border; with `borderless`, a small inset only.
struct CardFrame: ViewModifier {
    let padding: CGFloat
    let borderless: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        if borderless {
            content
                .padding(Metrics.xs)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        } else {
            content
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(Palette.surface, in: shape)
                .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        }
    }
}

struct MeterList: View {
    let meters: [MeterModel]

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md + 2) {
            ForEach(meters) { meter in
                MeterRow(meter: meter)
            }
        }
    }
}

/// Title and value, a thin bar coloured by level, and a caption. Stale readings are dimmed.
struct MeterRow: View {
    let meter: MeterModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs + 1) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: meter.title)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Metrics.sm)
                Text(verbatim: meter.value)
                    .font(Typography.numeric)
                    .foregroundStyle(meter.level.textColor)
            }
            if let fraction = meter.fraction {
                MeterBar(fraction: fraction, level: meter.level)
            }
            Text(verbatim: meter.caption)
                .font(Typography.small)
                .foregroundStyle(meter.isStale ? Palette.warning : Palette.textTertiary)
        }
        .lineLimit(1)
        .opacity(meter.isStale ? 0.6 : 1)
    }
}

/// A flat capsule track with the used share filled.
struct MeterBar: View {
    let fraction: Double
    let level: UsageLevel
    var height: CGFloat = 5

    var body: some View {
        Capsule()
            .fill(Palette.neutralSoft)
            .frame(height: height)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(level.barColor)
                        .frame(width: max(height, proxy.size.width * fraction))
                }
            }
            .accessibilityElement()
            .accessibilityValue(Text(verbatim: "\(Int((fraction * 100).rounded())) percent"))
    }
}

/// The sessions, trouble first: CPU, memory, running time, context and cost.
struct SessionLoadList: View {
    let rows: [SessionLoadRow]

    var body: some View {
        if rows.isEmpty {
            Text(verbatim: "No sessions running")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textTertiary)
        } else {
            VStack(spacing: Metrics.xs) {
                ForEach(rows) { row in
                    SessionLoadRowView(row: row)
                }
            }
        }
    }
}

struct SessionLoadRowView: View {
    let row: SessionLoadRow

    var body: some View {
        HStack(spacing: Metrics.md) {
            Circle()
                .fill(row.level.barColor)
                .frame(width: Metrics.dotSize, height: Metrics.dotSize)
            Text(verbatim: row.name)
                .font(Typography.body)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Metrics.md)
            if let uptime = row.uptime {
                Text(verbatim: uptime)
                    .foregroundStyle(row.isLongRunning ? Palette.warning : Palette.textTertiary)
            }
            if let context = row.context {
                Text(verbatim: context).foregroundStyle(row.contextLevel.textColor)
            }
            if let cost = row.cost {
                Text(verbatim: cost).foregroundStyle(Palette.textSecondary)
            }
            Text(verbatim: row.cpu)
                .foregroundStyle(row.cpuLevel.textColor)
                .frame(minWidth: 52, alignment: .trailing)
            Text(verbatim: row.memory)
                .foregroundStyle(row.memoryLevel.textColor)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .font(Typography.numeric)
        .lineLimit(1)
        .padding(.vertical, Metrics.xs + 1)
    }
}

extension UsageLevel {
    /// Bars and dots: accent, the vivid amber, red; grey with nothing to show.
    var barColor: Color {
        switch self {
        case .unavailable: Palette.textTertiary
        case .normal: Palette.accent
        case .warning: Palette.signal
        case .critical: Palette.danger
        }
    }

    /// Values: the text-safe amber for warnings.
    var textColor: Color {
        switch self {
        case .unavailable: Palette.textTertiary
        case .normal: Palette.textSecondary
        case .warning: Palette.warning
        case .critical: Palette.danger
        }
    }
}

/// Reads the agents' usage now (`AppModel.refreshUsage`), from a host that serves it. Its help
/// says that it starts Claude, which runs the user's hooks. Disabled for a minute after a click.
struct UsageRefreshButton: View {
    let model: AppModel

    var body: some View {
        if model.offersUsageRefresh {
            Button(action: model.refreshUsage) {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(Typography.small)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textSecondary)
            .disabled(model.usageRefreshWaits)
            .help(AppModel.usageRefreshHelp)
        }
    }
}
