import MCProtocol
import SwiftUI

/// R1-auth: one card per sign-in page the session shows, above its approvals. Each says
/// which Mac's browser opens the page, and on a client that the callback port is forwarded
/// to the Studio until the sign-in is done.
struct SignInCards: View {
    let model: SignInModel
    let sessionId: String

    var body: some View {
        VStack(spacing: Metrics.sm) {
            ForEach(model.cards(for: sessionId)) { card in
                SignInCard(card: card, forwards: model.forwards, thisMac: model.thisMac, actions: actions(for: card))
            }
        }
    }

    func actions(for card: SignInModel.Card) -> SignInCardActions {
        SignInCardActions(
            signIn: { model.requestSignIn(card.link) },
            cancel: { model.cancel(card.id) },
            dismiss: { model.dismiss(card.id) })
    }
}

struct SignInCardActions {
    let signIn: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void
}

/// The words on a sign-in card.
enum SignInText {
    static let lifetimeMinutes = Int(SignInModel.forwardLifetime.components.seconds / 60)

    static func title(_ link: SignInLink) -> String {
        "Sign-in page from " + link.site
    }

    /// Where the browser opens, and on a client what is forwarded.
    static func whereItOpens(port: Int, forwards: Bool, thisMac: String?) -> String {
        let mac = thisMac.map { "this Mac (\($0))" } ?? "this Mac"
        guard forwards else {
            return "Opens in the browser on \(mac), the Studio this session runs on."
        }
        return "Opens in the browser on \(mac), not on the Studio. Its port \(port) is forwarded to the Studio "
            + "until you’re signed in (\(lifetimeMinutes) min at most)."
    }

    /// What the card says once Sign in was clicked; nil before.
    static func status(_ phase: SignInModel.Phase) -> String? {
        switch phase {
        case .ready: nil
        case .opening: "Opening…"
        case .waiting: "Finish signing in in the browser. This card updates when the session gets the answer."
        case .signedIn: "Signed in."
        case .expired: "Not finished within \(lifetimeMinutes) minutes, so the forward was closed."
        case .failed(let reason): reason
        }
    }
}

struct SignInCard: View {
    let card: SignInModel.Card
    let forwards: Bool
    let thisMac: String?
    let actions: SignInCardActions

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.md) {
            Image(systemName: card.phase == .signedIn ? "checkmark.circle.fill" : "person.badge.key.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(card.phase == .signedIn ? Palette.success : Palette.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: SignInText.title(card.link))
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Text(verbatim: SignInText.whereItOpens(port: card.link.port, forwards: forwards, thisMac: thisMac))
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let status = SignInText.status(card.phase) {
                    Text(verbatim: status)
                        .font(Typography.secondary.weight(.medium))
                        .foregroundStyle(statusColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Metrics.md)
            buttons
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: SignInText.title(card.link)))
    }

    private var statusColor: Color {
        switch card.phase {
        case .failed, .expired: Palette.danger
        case .signedIn: Palette.success
        case .ready, .opening, .waiting: Palette.textSecondary
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: Metrics.sm) {
            switch card.phase {
            case .ready, .failed, .expired:
                pill(card.phase == .ready ? "Sign in" : "Try again", symbol: "safari", kind: .primary, action: actions.signIn)
                pill("Not now", symbol: nil, kind: .quiet, action: actions.dismiss)
            case .opening:
                ProgressView().controlSize(.small)
            case .waiting:
                pill("Cancel", symbol: nil, kind: .outline, action: actions.cancel)
            case .signedIn:
                pill("Done", symbol: nil, kind: .outline, action: actions.dismiss)
            }
        }
        .fixedSize()
    }

    private func pill(_ title: String, symbol: String?, kind: PillStyle.Kind, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            PillLabel(title: title, symbol: symbol, key: nil)
        }
        .buttonStyle(PillStyle(kind: kind))
    }
}
