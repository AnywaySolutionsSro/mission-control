import MCProtocol
import SwiftUI

/// The menu bar extra: what waits on you, with one-click approve and deny.
public struct MenuBarView: View {
    static let maxRows = 5

    let model: AppModel
    let onOpen: @MainActor () -> Void

    public init(model: AppModel, onOpen: @escaping @MainActor () -> Void) {
        self.model = model
        self.onOpen = onOpen
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                Text(verbatim: model.waitingCount == 0 ? "All clear" : "\(model.waitingCount) waiting on you")
                    .font(Typography.title)
                    .foregroundStyle(model.waitingCount == 0 ? Palette.textPrimary : Palette.signal)
                Spacer()
                ConnectionDot(state: model.connection)
            }
            if model.pendingCards.isEmpty {
                Text("Nothing needs you right now.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            } else {
                VStack(spacing: Metrics.sm) {
                    ForEach(model.pendingCards.prefix(Self.maxRows)) { card in
                        MenuBarRow(model: model, card: card)
                    }
                }
            }
            Divider()
            Button(action: onOpen) {
                HStack {
                    Text("Open Mission Control")
                    Spacer()
                    KeyCap(label: "⌘O")
                }
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("o", modifiers: .command)
        }
        .padding(Metrics.lg)
        .frame(width: Metrics.menuBarWidth)
    }
}

/// A one-line pending decision with compact approve and deny buttons.
struct MenuBarRow: View {
    let model: AppModel
    let card: DecisionCardModel

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Capsule()
                .fill(Palette.signal)
                .frame(width: Metrics.accentWidth, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: card.headline)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                AgeText(model: model, since: card.createdAt, prefix: card.projectName + " · ")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: Metrics.xs)
            Button(action: deny) { Image(systemName: "xmark") }
                .buttonStyle(PillStyle(kind: .outline))
                .help("Deny")
            Button(action: approve) { Image(systemName: "checkmark") }
                .buttonStyle(PillStyle(kind: .primary))
                .help("Approve")
        }
    }

    func approve() {
        model.decide(id: card.id, verdict: .allow)
    }

    func deny() {
        model.decide(id: card.id, verdict: .deny)
    }
}

/// A coloured dot for the connection state.
struct ConnectionDot: View {
    let state: ConnectionState

    var body: some View {
        Circle()
            .fill(ConnectionDescription.describe(state).tone.color)
            .frame(width: 7, height: 7)
            .help(ConnectionDescription.describe(state).status)
    }
}
