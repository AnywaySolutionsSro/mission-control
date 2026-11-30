import SwiftUI

/// The sidebar footer's usage meters: one per shown agent ("Claude weekly", "Codex weekly"),
/// the same rows the Dashboard's Usage card heads each agent with (`DashboardModel.sidebar`).
/// A reading Octopod has not had yet reads "not known yet" with no bar; a stale one is dimmed
/// and says how old it is. The sidebar is laid out at full width and clipped, so the rail
/// has its own compact copy in the icon column. Opens the Dashboard. Hidden while no agent
/// is shown.
struct SidebarUsageMeter: View {
    let model: AppModel
    let isExpanded: Bool

    var body: some View {
        let meters = model.dashboard.sidebar
        if !meters.isEmpty {
            Button(action: open) {
                ZStack(alignment: .leading) {
                    VStack(alignment: .leading, spacing: Metrics.sm) {
                        ForEach(meters) { full($0) }
                    }
                    .padding(.horizontal, Metrics.md)
                    .opacity(isExpanded ? 1 : 0)
                    VStack(spacing: Metrics.sm) {
                        ForEach(meters) { rail($0) }
                    }
                    .frame(width: Metrics.sidebarRailItem)
                    .opacity(isExpanded ? 0 : 1)
                }
                .padding(.vertical, Metrics.xs)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu(menuItems: menu)
            .help(meters.map { "\($0.title): \($0.value), \($0.caption)" }.joined(separator: "\n"))
            .padding(.bottom, Metrics.sm)
        }
    }

    private func full(_ meter: MeterModel) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(spacing: Metrics.xs) {
                Text(verbatim: meter.title)
                    .foregroundStyle(Palette.textTertiary)
                Spacer(minLength: 0)
                Text(verbatim: meter.fraction == nil ? UsageMeters.notKnown : meter.value)
                    .foregroundStyle(meter.fraction == nil ? Palette.textTertiary : meter.level.textColor)
            }
            .font(Typography.small)
            .lineLimit(1)
            if let fraction = meter.fraction {
                MeterBar(fraction: fraction, level: meter.level, height: 3)
            }
            if meter.isStale {
                Text(verbatim: meter.caption)
                    .font(Typography.small)
                    .foregroundStyle(Palette.warning)
                    .lineLimit(1)
            }
        }
        .opacity(meter.isStale ? 0.6 : 1)
    }

    private func rail(_ meter: MeterModel) -> some View {
        VStack(spacing: Metrics.xs) {
            Text(verbatim: meter.value)
                .font(Typography.railBadge)
                .foregroundStyle(meter.level.textColor)
                .lineLimit(1)
                .fixedSize()
            MeterBar(fraction: meter.fraction ?? 0, level: meter.level, height: 3)
                .padding(.horizontal, Metrics.xs)
                .opacity(meter.fraction == nil ? 0 : 1)
        }
        .opacity(meter.isStale ? 0.6 : 1)
    }

    func open() {
        model.show(.dashboard)
    }

    func menu() -> UsageRefreshMenu {
        UsageRefreshMenu(model: model)
    }
}

/// The sidebar meters' context menu: Refresh Usage, from a host that serves it.
struct UsageRefreshMenu: View {
    let model: AppModel

    var body: some View {
        if model.offersUsageRefresh {
            Button("Refresh Usage", action: model.refreshUsage)
                .disabled(model.usageRefreshWaits)
                .help(AppModel.usageRefreshHelp)
        }
    }
}
