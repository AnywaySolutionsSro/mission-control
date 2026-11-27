import MCProtocol
import SwiftUI

/// How a connection state reads: a status line and a tone for its dot.
enum ConnectionDescription {
    enum Tone {
        case good, pending, bad

        var color: Color {
            switch self {
            case .good: Palette.positive
            case .pending: Palette.textTertiary
            case .bad: Palette.danger
            }
        }
    }

    static let maxErrorLength = 60

    static func describe(_ state: ConnectionState) -> (status: String, tone: Tone) {
        switch state {
        case .connecting:
            ("connecting…", .pending)
        case .connected:
            ("connected", .good)
        case .reconnecting(let attempt):
            ("reconnecting · attempt \(attempt)", .pending)
        case .failed(let reason):
            ("failed · " + CardText.plain(reason, maxLength: maxErrorLength), .bad)
        }
    }
}

/// The host status at the bottom of the sidebar: `studio.local · connected`.
struct ConnectionView: View {
    let state: ConnectionState
    let hostLabel: String

    var body: some View {
        let description = ConnectionDescription.describe(state)
        HStack(spacing: Metrics.sm + 2) {
            Circle()
                .fill(description.tone.color)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: hostLabel)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: description.status)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(Metrics.md)
        .background(Palette.neutralSoft, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
    }
}

/// A calm banner over the content while the host is unreachable. Nothing is lost:
/// decisions replay from the cursor when the link returns.
struct ConnectionBanner: View {
    let state: ConnectionState
    let hostLabel: String

    var body: some View {
        if state != .connected {
            let description = ConnectionDescription.describe(state)
            HStack(spacing: Metrics.sm) {
                Circle()
                    .fill(description.tone.color)
                    .frame(width: 7, height: 7)
                Text(verbatim: hostLabel + " · " + description.status)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text("Decisions sync when the link is back.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            .padding(.horizontal, Metrics.lg)
            .frame(height: Metrics.pillHeight + 4)
            .mcGlass(in: Capsule())
            .padding(.top, Metrics.md)
        }
    }
}
