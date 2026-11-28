import MCProtocol
import SwiftUI

/// "Recover N sessions": shown at the top of the window while sessions wait to be resumed
/// after the Studio or its host restarted. Each row resumes one conversation; the button
/// resumes them all. Nothing is re-sent to the agents. A resume is never queued while
/// offline, so the buttons need a live connection.
struct RecoveryBanner: View {
    static let maxRows = 4

    let model: AppModel

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        let rows = model.interruptedSessions
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: Metrics.md) {
                header(count: rows.count)
                VStack(spacing: Metrics.xxs) {
                    ForEach(rows.prefix(Self.maxRows)) { row in
                        RecoveryRow(model: model, row: row)
                    }
                }
                if rows.count > Self.maxRows {
                    Text(verbatim: "and \(rows.count - Self.maxRows) more")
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

    private func header(count: Int) -> some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Palette.warning)
                .frame(width: 32, height: 32)
                .background(Palette.signalSoft, in: Circle())
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: Self.title(count: count))
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                Text("The Studio restarted while they ran. Resuming continues each conversation; nothing is sent again and approvals are asked again.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Metrics.md)
            Button(action: model.resumeAllInterrupted) {
                PillLabel(title: count == 1 ? "Resume" : "Resume All", symbol: "play.fill", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(model.connection != .connected)
        }
    }

    static func title(count: Int) -> String {
        count == 1 ? "Recover 1 session" : "Recover \(count) sessions"
    }
}

/// One interrupted session: its name, project and task, and its own Resume.
struct RecoveryRow: View {
    let model: AppModel
    let row: SessionRowModel

    var body: some View {
        HStack(spacing: Metrics.md) {
            AgentBadge(agent: row.agent)
                .frame(width: 68, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.name)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: row.task.isEmpty ? row.projectName : row.projectName + " · " + row.task)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: Metrics.md)
            Button(action: resume) {
                PillLabel(title: "Resume", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(model.connection != .connected)
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.xs + 2)
        .background(Palette.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    func resume() {
        model.resume(sessionId: row.id)
    }
}
