import MCProtocol
import SwiftUI

/// How a connection state reads: a status line and a tone for its dot.
enum ConnectionDescription {
    enum Tone {
        case good, pending, bad

        var color: Color {
            switch self {
            case .good: Palette.success
            case .pending: Palette.signal
            case .bad: Palette.danger
            }
        }

        var soft: Color {
            switch self {
            case .good: Palette.successSoft
            case .pending: Palette.warningSoft
            case .bad: Palette.dangerSoft
            }
        }
    }

    static let maxErrorLength = 60

    /// `Offline — showing cached state from 12:40` (24-hour clock, in `timeZone`).
    static func offlineLine(since date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let time = String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        return "Offline — showing cached state from " + time
    }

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

/// The host status at the bottom of the sidebar: `studio.local · connected`, with the
/// link's round-trip time and signal bars once a ping has been answered.
struct ConnectionView: View {
    let state: ConnectionState
    let hostLabel: String
    var latency: Duration?

    var body: some View {
        let description = ConnectionDescription.describe(state)
        let quality = latency.map(LinkQuality.init(latency:))
        HStack(spacing: Metrics.sm + 2) {
            Circle()
                .fill(description.tone.color)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: hostLabel)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: description.status + (quality.map { " · " + $0.label } ?? ""))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let quality {
                Image(systemName: "cellularbars", variableValue: quality.strength)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(quality.tone.color)
                    .help("Round trip to the host: " + quality.label)
            }
        }
        .padding(Metrics.md)
        .background(description.tone.soft, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                .strokeBorder(description.tone.color.opacity(0.25), lineWidth: 1)
        )
    }
}

/// A calm banner over the content while the host is unreachable. Nothing is lost:
/// decisions replay from the cursor when the link returns. While it shows a state that is
/// no longer live (cached, or from before the drop), it says so, and from when.
///
/// The window shows it only before the first live link and for a failed one
/// (`AppModel.showsConnectionBanner`): a drop of a live link gets the quiet
/// `ReconnectChipView` instead, so a blip moves nothing on screen.
struct ConnectionBanner: View {
    let state: ConnectionState
    let hostLabel: String
    var offlineSince: Date?
    var isShown = true
    @Environment(\.timeZone) private var timeZone

    var body: some View {
        if state != .connected, isShown {
            let description = ConnectionDescription.describe(state)
            HStack(spacing: Metrics.sm) {
                Circle()
                    .fill(description.tone.color)
                    .frame(width: 7, height: 7)
                if let offlineSince {
                    Text(verbatim: ConnectionDescription.offlineLine(since: offlineSince, timeZone: timeZone))
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: hostLabel + " · " + description.status)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                } else {
                    Text(verbatim: hostLabel + " · " + description.status)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Text("Decisions sync when the link is back.")
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Metrics.lg)
            .frame(height: Metrics.pillHeight + 4)
            .background(Layers.panel, in: Capsule())
            .flatLayer(Capsule(), fill: description.tone.soft, stroke: description.tone.color.opacity(0.35))
            .padding(.top, Metrics.md)
        }
    }
}

// MARK: - Role picker

/// First launch: how this Mac takes part. The Studio hosts sessions and is the full UI for
/// them; a laptop connects to the Studio over ssh. The chosen option takes the accent:
/// a blue tint, rim and check.
public struct RoleSetupView: View {
    let shell: AppShell

    public init(shell: AppShell) {
        self.shell = shell
    }

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
    }

    public var body: some View {
        let form = shell.setup
        VStack(alignment: .leading, spacing: Metrics.xl) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                HStack(spacing: Metrics.sm) {
                    BrandMark().frame(width: 16, height: 16)
                    Text("Octopod").font(Typography.title)
                }
                .foregroundStyle(Palette.textPrimary)
                Text("How does this Mac take part?")
                    .font(Typography.display)
                    .foregroundStyle(Palette.textPrimary)
                Text("You can change this later from the Octopod menu.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
            HStack(spacing: Metrics.md) {
                ForEach(RoleOption.Choice.all) { choice in
                    RoleOption(form: form, choice: choice)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if form.role == .client {
                StudioFields(form: form)
            }
            HStack {
                Text(verbatim: shell.versionLabel)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
                Spacer()
                Button(action: shell.choose) {
                    PillLabel(title: "Continue", symbol: nil, key: "↩")
                }
                .buttonStyle(PillStyle(kind: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!form.canContinue)
            }
        }
        .padding(Metrics.xxl)
        .frame(width: 620)
        .flatLayer(panel)
        .shadow(color: .black.opacity(0.3), radius: 30, y: 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Backdrop(isWaiting: false) }
    }
}

/// One role, as a selectable tile.
struct RoleOption: View {
    struct Choice: Identifiable, Equatable {
        let role: AppRole
        let symbol: String
        let title: String
        let detail: String

        var id: AppRole { role }

        static let all = [
            Choice(
                role: .both,
                symbol: "desktopcomputer",
                title: "This Mac runs the sessions",
                detail: "The Studio: hosts Claude sessions in tmux, with the inbox, approvals and live terminals right here."
            ),
            Choice(
                role: .client,
                symbol: "laptopcomputer",
                title: "Connect to my Studio",
                detail: "A laptop: approve, reply and watch the Studio’s sessions over ssh."
            ),
        ]
    }

    let form: SetupForm
    let choice: Choice

    private var isSelected: Bool { form.role == choice.role }

    private var tile: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: Metrics.sm) {
                HStack {
                    Image(systemName: choice.symbol)
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
                    Spacer()
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isSelected ? Palette.accent : Palette.textTertiary)
                }
                .frame(height: 26)
                Text(verbatim: choice.title)
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: choice.detail)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Metrics.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(isSelected ? Palette.accentSoft : Palette.neutralSoft.opacity(0.4), in: tile)
            .overlay(tile.strokeBorder(isSelected ? Palette.accent.opacity(0.7) : Palette.stroke, lineWidth: isSelected ? 1.5 : 1))
            .contentShape(tile)
        }
        .buttonStyle(.plain)
    }

    func select() {
        form.role = choice.role
    }
}

/// The ssh destination and the Studio's control socket, validated as typed.
struct StudioFields: View {
    @Bindable var form: SetupForm

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: "Studio (ssh)")
            SetupField(placeholder: "you@studio.local", text: $form.host, mono: false)
            SectionLabel(title: "Control socket on the Studio")
                .padding(.top, Metrics.xs)
            SetupField(
                placeholder: "/Users/you/Library/Application Support/Octopod/control.sock",
                text: $form.socketPath,
                mono: true
            )
            if let problem = form.problem {
                Text(verbatim: problem)
                    .font(Typography.small)
                    .foregroundStyle(Palette.danger)
            } else {
                Text("Uses your ssh keys (BatchMode). The path is filled in from the user name.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }
}

/// A recessed, well-style text field.
struct SetupField: View {
    let placeholder: String
    @Binding var text: String
    let mono: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(mono ? Typography.monoSmall : Typography.body)
            .autocorrectionDisabled()
            .padding(.horizontal, Metrics.md)
            .frame(height: Metrics.controlHeight + 4)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                    .strokeBorder(Palette.stroke, lineWidth: 1)
            )
    }
}
