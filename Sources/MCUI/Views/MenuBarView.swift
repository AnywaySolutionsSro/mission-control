import MCProtocol
import SwiftUI

/// The menu bar extra: what waits on you, with one-click approve and deny.
public struct MenuBarView: View {
    static let maxRows = 5

    let model: AppModel
    let lock: AppLock?
    let onOpen: @MainActor () -> Void

    public init(model: AppModel, lock: AppLock? = nil, onOpen: @escaping @MainActor () -> Void) {
        self.model = model
        self.lock = lock
        self.onOpen = onOpen
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            HStack {
                Text(verbatim: model.waitingCount == 0 ? "All clear" : "\(model.waitingCount) waiting on you")
                    .font(Typography.title)
                    .foregroundStyle(model.waitingCount == 0 ? Palette.success : Palette.warning)
                Spacer()
                if !model.canDecide || model.isQueueing {
                    Text(verbatim: model.canDecide ? "offline · sent when reconnected" : "offline · decisions paused")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
                ConnectionDot(state: model.connection)
            }
            if lock?.isLocked == true {
                // Locked: the count above, but no commands and nothing to approve here.
                Label("Locked. Open the app to unlock.", systemImage: "lock.fill")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            } else if model.pendingCards.isEmpty {
                Text("Nothing needs you right now.")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            } else {
                VStack(spacing: Metrics.md) {
                    ForEach(model.pendingCards.prefix(Self.maxRows)) { card in
                        MenuBarRow(model: model, card: card, onOpen: onOpen)
                    }
                }
            }
            Divider()
            Button(action: onOpen) {
                HStack {
                    Text("Open Octopod")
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

/// A pending decision with its command, deny, and approve when the whole command
/// is visible. A command that is cut or had hidden characters must be opened in
/// the window first, so nothing is approved unseen.
struct MenuBarRow: View {
    let model: AppModel
    let card: DecisionCardModel
    let onOpen: @MainActor () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.sm) {
            Capsule()
                .fill(Palette.signal)
                .frame(width: Metrics.accentWidth)
                .frame(maxHeight: .infinity)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: card.headline)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                if let question = card.question {
                    Text(verbatim: question.title)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(2)
                } else {
                    Text(verbatim: card.inlineDetail.text)
                        .font(Typography.monoSmall)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if card.inlineDetail.hadHiddenCharacters {
                        Chip(text: "hidden characters", tone: .danger, symbol: "eye.trianglebadge.exclamationmark")
                    }
                }
                AgeText(model: model, since: card.createdAt, prefix: card.projectName + " · ")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Metrics.xs)
            buttons
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var buttons: some View {
        if card.question != nil {
            // A question is answered in the window, never from here.
            Button(action: open) { Text("Answer") }
                .buttonStyle(PillStyle(kind: .primary))
                .help("Answer Claude's question in Octopod")
        } else {
            decisionButtons
        }
    }

    private var decisionButtons: some View {
        HStack(spacing: Metrics.xs + 2) {
            Button(action: deny) { Image(systemName: "xmark") }
                .buttonStyle(PillStyle(kind: .deny))
                .help("Deny")
                .disabled(!model.canDecide)
            if card.canApproveInline {
                Button(action: approve) { Image(systemName: "checkmark") }
                    .buttonStyle(PillStyle(kind: .approve))
                    .help("Approve")
                    .disabled(!model.canDecide)
            } else {
                Button(action: open) { Text("Open") }
                    .buttonStyle(PillStyle(kind: .primary))
                    .help(Self.openHelp(card))
            }
        }
    }

    /// A plan or a form is reviewed on its own card; anything else needs its full command seen.
    static func openHelp(_ card: DecisionCardModel) -> String {
        card.decidedOnItsCard ? "Review it in Octopod" : "Review the full command in Octopod"
    }

    func approve() {
        guard card.canApproveInline else { return }
        model.decide(id: card.id, verdict: .allow)
    }

    func deny() {
        model.decide(id: card.id, verdict: .deny)
    }

    func open() {
        model.show(.inbox)
        model.select(decision: card.id)
        onOpen()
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
