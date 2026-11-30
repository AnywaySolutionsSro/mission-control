import MCProtocol
import SwiftUI

/// The chip at the top of the window while any standing grant is live, on every client (assistant
/// spec §7.3): what the Supervisor may do, where, and the time left. Its menu revokes one grant,
/// revokes it and interrupts its sessions, or revokes every grant (⌃⌘.).
struct GrantChip: View {
    let model: AppModel

    var body: some View {
        let live = model.liveGrants
        if let text = GrantWords.chip(live, now: model.now) {
            HStack(spacing: Metrics.sm) {
                Chip(text: text, tone: .signal, symbol: "key.fill")
                    .help("The Supervisor acts without asking within these grants.")
                    .accessibilityLabel(text)
                Button(action: revokeAll) {
                    PillLabel(title: "Revoke all", symbol: nil, key: ShortcutCatalog.hint(for: .revokeAllGrants))
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
                .help(Self.revokeAllTitle)
                Menu {
                    ForEach(live) { grant in
                        Section(GrantWords.scope(grant.scope, uses: grant.uses, project: grant.projectPath)) {
                            Button("Revoke") { model.revokeGrant(grant.id) }
                            Button("Revoke and interrupt its sessions") { model.revokeGrant(grant.id, interruptSessions: true) }
                        }
                    }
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

    /// "Revoke all grants (⌃⌘.)": the key from the shortcut table.
    static var revokeAllTitle: String {
        "Revoke all grants" + (ShortcutCatalog.hint(for: .revokeAllGrants).map { " (\($0))" } ?? "")
    }
}

/// "by Supervisor" on a session a standing grant started.
struct BySupervisorChip: View {
    let model: AppModel
    let sessionId: String

    var body: some View {
        if model.startedByGrant(sessionId) {
            Chip(text: Self.text, tone: .violet, symbol: "key")
                .help("Started by the Supervisor under a grant you gave")
        }
    }

    static let text = "by Supervisor"
}
