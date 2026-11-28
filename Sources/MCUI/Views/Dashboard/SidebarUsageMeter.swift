import SwiftUI

/// The sidebar footer's small usage meter: the binding limit's share and a thin bar.
/// The sidebar is laid out at full width and clipped, so the rail has its own compact
/// copy in the icon column. Opens the Dashboard. Hidden while no limit is reported.
struct SidebarUsageMeter: View {
    let model: AppModel
    let isExpanded: Bool

    var body: some View {
        if let meter = model.dashboard.compact, let fraction = meter.fraction {
            Button(action: open) {
                ZStack(alignment: .leading) {
                    full(meter, fraction: fraction)
                        .padding(.horizontal, Metrics.md)
                        .opacity(isExpanded ? 1 : 0)
                    rail(meter, fraction: fraction)
                        .frame(width: Metrics.sidebarRailItem)
                        .opacity(isExpanded ? 0 : 1)
                }
                .padding(.vertical, Metrics.xs)
                .opacity(meter.isStale ? 0.6 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(meter.title): \(meter.value), \(meter.caption)")
            .padding(.bottom, Metrics.sm)
        }
    }

    private func full(_ meter: MeterModel, fraction: Double) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            HStack(spacing: Metrics.xs) {
                Text(verbatim: meter.title)
                    .foregroundStyle(Palette.textTertiary)
                Spacer(minLength: 0)
                Text(verbatim: meter.value)
                    .foregroundStyle(meter.level.textColor)
            }
            .font(Typography.small)
            .lineLimit(1)
            MeterBar(fraction: fraction, level: meter.level, height: 3)
        }
    }

    private func rail(_ meter: MeterModel, fraction: Double) -> some View {
        VStack(spacing: Metrics.xs) {
            Text(verbatim: meter.value)
                .font(Typography.railBadge)
                .foregroundStyle(meter.level.textColor)
                .lineLimit(1)
                .fixedSize()
            MeterBar(fraction: fraction, level: meter.level, height: 3)
                .padding(.horizontal, Metrics.xs)
        }
    }

    func open() {
        model.show(.dashboard)
    }
}
