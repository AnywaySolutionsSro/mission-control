import MCProtocol
import SwiftUI

/// "Allow everything?" asked in the composer before the mode switch is sent.
struct BypassConfirmation {
    let confirm: () -> Void
    let cancel: () -> Void
}

/// Above the chips while "Allow everything" waits for a yes: what it means, and the two
/// answers. ⇧⇥ again moves past it.
struct BypassConfirmBar: View {
    static let title = "Switch to Allow everything?"
    static let switchTitle = "Allow everything"
    static let keepTitle = "Keep current mode"

    let confirmation: BypassConfirmation

    var body: some View {
        let style = PermissionModeStyle.of(.bypass)
        HStack(spacing: Metrics.sm) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.danger)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: Self.title).font(Typography.bodyEmphasis).foregroundStyle(Palette.textPrimary)
                Text(verbatim: style.explanation)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: Metrics.sm)
            Button(action: confirmation.cancel) { PillLabel(title: Self.keepTitle, symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
            Button(action: confirmation.confirm) {
                PillLabel(title: Self.switchTitle, symbol: style.symbol, key: nil)
            }
            .buttonStyle(PillStyle(kind: .deny))
        }
        .padding(Metrics.sm)
        .background(Palette.dangerSoft, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title)
    }
}
