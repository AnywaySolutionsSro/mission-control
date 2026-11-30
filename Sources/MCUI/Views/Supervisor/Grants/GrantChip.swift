import MCProtocol
import SwiftUI

/// The chip at the top of the window while any standing grant is live, on every client (assistant
/// spec §7.3): what the Supervisor may do, where, and the time left. Its menu revokes one grant,
/// revokes it and interrupts its sessions, or revokes every grant (⌃⌘.).
struct GrantChip: View {
    let model: AppModel

    var body: some View {
        let live = model.liveGrants
        if let text = GrantWords.chip(live, now: model.now, title: model.goalTitle) {
            HStack(spacing: Metrics.sm) {
                Chip(text: text, tone: .signal, symbol: "key.fill")
                    .help("The Supervisor acts without asking within these grants.")
                    .accessibilityLabel(text)
                    .opacity(model.grantsAreStale ? 0.6 : 1)
                if let note = Self.note(stale: model.grantsAreStale, pending: !model.grants.pendingRevokes.isEmpty) {
                    Text(verbatim: note)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                }
                Button(action: revokeAll) {
                    PillLabel(title: "Revoke all", symbol: nil, key: ShortcutCatalog.hint(for: .revokeAllGrants))
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
                .help(Self.revokeAllTitle)
                Menu {
                    ForEach(live, content: grantSection)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Revoke one grant, or revoke it and interrupt its sessions")
                .accessibilityLabel("Each grant")
            }
            .padding(.vertical, Metrics.xs)
            .frame(maxWidth: .infinity)
        }
    }

    func revokeAll() {
        _ = model.revokeAllGrants()
    }

    static let staleNote = "Not connected: these grants may have changed on the Studio"
    static let pendingNote = "Revoke pending: sent when the link returns"

    /// What the chip says beside it while the link is down: a revoke waiting for the link, or
    /// that what it shows may be out of date. Nil while connected.
    static func note(stale: Bool, pending: Bool) -> String? {
        guard stale else { return nil }
        return pending ? pendingNote : staleNote
    }

    /// One grant's rows of the menu: Revoke, and Revoke and interrupt its sessions.
    func grantSection(_ grant: SupervisorGrant) -> some View {
        Section(GrantWords.scope(of: grant, title: model.goalTitle)) {
            ChoiceButton(value: grant.id, choose: revoke) { Text("Revoke") }
            ChoiceButton(value: grant.id, choose: revokeAndInterrupt) { Text("Revoke and interrupt its sessions") }
        }
    }

    func revoke(_ id: UUID) {
        model.revokeGrant(id)
    }

    func revokeAndInterrupt(_ id: UUID) {
        model.revokeGrant(id, interruptSessions: true)
    }

    /// "Revoke all grants (⌃⌘.)": the key from the shortcut table.
    static var revokeAllTitle: String {
        "Revoke all grants" + ShortcutCatalog.helpSuffix(ShortcutCatalog.hint(for: .revokeAllGrants))
    }
}

/// "by Supervisor" on a session a standing grant started, or sent a message to or controlled.
struct BySupervisorChip: View {
    let model: AppModel
    let sessionId: String

    var body: some View {
        if model.startedByGrant(sessionId) {
            Chip(text: Self.text, tone: .violet, symbol: "key")
                .help("The Supervisor started this session, or acted in it, under a grant you gave")
        }
    }

    static let text = "by Supervisor"
}

/// "End session" on a card carried out under a grant (assistant spec §7.3.3), while the session
/// it started runs. Asked twice: the first click turns it into "End it now?".
struct GrantSessionEnd: View {
    let model: AppModel
    let record: SupervisorProposal?

    var body: some View {
        if let session = model.grantSession(of: record) {
            let confirming = model.grants.endingSession == session.id
            ChoiceButton(value: session, choose: press) {
                PillLabel(title: confirming ? Self.confirmTitle : Self.title, symbol: "stop.circle", key: nil)
            }
            .buttonStyle(PillStyle(kind: confirming ? .deny : .outline))
            .fixedSize()
            .help("End the session the Supervisor started under your grant")
        }
    }

    static let title = "End session"
    static let confirmTitle = "End it now?"

    func press(_ session: SessionInfo) {
        model.endGrantSession(session.id)
    }
}
