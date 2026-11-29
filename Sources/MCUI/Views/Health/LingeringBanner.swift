import MCProtocol
import SwiftUI

/// "N terminal sessions from before the update are still running": shown at the top of the
/// window while the Studio lists agents that run without Octopod. Each row has its own End;
/// End all ends every row. The Studio ends only what is still the same process, and only
/// on these clicks. An End is never queued while offline, so the buttons need a live link.
struct LingeringBanner: View {
    static let maxRows = 4

    let model: AppModel

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        let store = model.lingering
        if store.isShown {
            VStack(alignment: .leading, spacing: Metrics.md) {
                if store.checkFailed {
                    LingeringCheckRow(model: model)
                }
                if !store.sessions.isEmpty {
                    header(store)
                    VStack(spacing: Metrics.xxs) {
                        ForEach(store.sessions.prefix(Self.maxRows)) { item in
                            LingeringRow(model: model, item: item)
                        }
                    }
                }
                if store.sessions.count > Self.maxRows {
                    Text(verbatim: "and \(store.sessions.count - Self.maxRows) more")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .padding(.leading, Metrics.md)
                }
            }
            .padding(Metrics.lg)
            .frame(maxWidth: 720, alignment: .leading)
            .background(Layers.panel, in: shape)
            .flatLayer(shape, fill: Palette.signalSoft, stroke: Palette.signal.opacity(0.35))
            .padding(.top, Metrics.md)
            .padding(.horizontal, Metrics.xl)
        }
    }

    private func header(_ store: LingeringStore) -> some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            Image(systemName: "terminal")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.warning)
                .frame(width: 32, height: 32)
                .background(Palette.signalSoft, in: Circle())
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: AppModel.lingeringTitle(terminals: store.terminals.count, agents: store.agents.count))
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                Text("Octopod does not drive them, and their conversations cannot be resumed here while they run. End stops one; its conversation stays on disk.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            if store.endable.count > 1 {
                Button(action: model.endAllLingering) {
                    PillLabel(title: "End All", symbol: "stop.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .disabled(!store.endable.contains(where: model.canEndLingering))
            }
        }
    }
}

/// One lingering agent: its agent, its name, where it runs, and its own End.
struct LingeringRow: View {
    let model: AppModel
    let item: LingeringSession

    var body: some View {
        HStack(spacing: Metrics.md) {
            AgentBadge(agent: item.agent)
                .frame(width: 68, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.name)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: Self.detail(item))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: Metrics.md)
            Button(action: end) {
                PillLabel(title: "End", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(!model.canEndLingering(item))
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.xs + 2)
        .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    func end() {
        model.endLingering(item)
    }

    /// "Terminal · <folder>", or why an agent cannot be taken over.
    static func detail(_ item: LingeringSession) -> String {
        switch item.kind {
        case .agent: "Codex no longer trusts this folder, so Octopod cannot take its agent over"
        case .terminal: ["Terminal", item.cwd].compactMap { $0 }.joined(separator: " · ")
        case .unknown: "Shown by a newer Studio"
        }
    }
}

/// The check for terminal sessions from before the update keeps failing: nothing is resumed
/// until it succeeds (Retry) or the user continues without it.
struct LingeringCheckRow: View {
    static let title = "Octopod can't check for terminal sessions from before the update (tmux failed)"
    static let detail = "Until it can, no conversation is resumed. Continuing without checking may run a conversation twice if an old terminal still runs it."

    let model: AppModel

    var body: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.warning)
                .frame(width: 32, height: 32)
                .background(Palette.signalSoft, in: Circle())
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title)
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: Self.detail)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: model.retryLingeringCheck) {
                PillLabel(title: "Retry", symbol: "arrow.clockwise", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(!model.canDecideLingeringCheck)
            Button(action: model.skipLingeringCheck) {
                PillLabel(title: "Continue without checking", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(!model.canDecideLingeringCheck)
        }
    }
}
