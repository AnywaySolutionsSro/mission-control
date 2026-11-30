import MCProtocol
import SwiftUI

/// Settings › Supervisor › Grants: the switch (on the Studio), and the activity list on every
/// Mac: each grant given, used, revoked or expired, newest first, from the Studio's audit.
struct SupervisorGrantsCard: View {
    let model: AppModel?
    /// The Studio's switch; nil on a laptop, where it is only shown.
    var enabled: Binding<Bool>?

    var body: some View {
        SettingsCard(title: "Grants") {
            if let enabled {
                SettingsRow(
                    title: "Let me give the Supervisor grants",
                    detail: "Off by default. A grant lets it start, message or control its own sessions in one project without asking each time, for at most 8 hours. It never approves anything for a session. Turning this off revokes every grant."
                ) {
                    SettingsSwitch(isOn: enabled)
                }
            }
            if let model, model.hostFeatures.contains(.grants) {
                ActivityList(model: model)
            }
        }
    }
}

struct ActivityList: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack {
                Text("Activity")
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Metrics.md)
                Button(action: model.requestGrantActivity) {
                    PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .disabled(!model.hostServesGrants)
            }
            if model.grants.activity.isEmpty {
                SettingsNote(symbol: "key", text: Self.emptyText)
            }
            ForEach(Array(model.grants.activity.prefix(Self.shown).enumerated()), id: \.offset) { row in
                ActivityRow(row: row.element)
            }
        }
        .onAppear(perform: model.requestGrantActivity)
    }

    static let emptyText = "No grant was given yet."
    /// Rows drawn at most; the Studio keeps them all.
    static let shown = 200
}

struct ActivityRow: View {
    let row: GrantActivity

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(verbatim: GrantWords.kind(row.kind))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(row.kind == .used ? Palette.accent : Palette.textSecondary)
                .frame(width: 64, alignment: .leading)
            Text(verbatim: GrantWords.scope(row.grant.scope, project: row.grant.projectPath))
                .font(Typography.small)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(2)
            Spacer(minLength: Metrics.md)
            Text(row.at, format: .dateTime.month().day().hour().minute())
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
        }
    }
}
