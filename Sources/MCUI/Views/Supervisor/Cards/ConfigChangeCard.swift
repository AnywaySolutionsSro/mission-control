import MCProtocol
import SwiftUI

/// A change to the agents' config the doctor proposes (spec §15.4): each file with what
/// happens to it, the host's whole diff, where the backup goes, and Apply, which works only
/// once the diff was opened in full ("Show all"). After the host applied it: "Applied" and
/// Undo. The diff is the host's; the click sends only the message id.
struct ConfigChangeCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: ConfigChangeProposalModel
    /// The diff as the user opened it with "Show all".
    @State private var openedText: String?

    var body: some View {
        let gate = FullTextGate.opened(proposal.diff, openedText: openedText, intact: proposal.intact)
        let state = model.configChangeState(messageId)
        ActionCardFrame {
            HStack(spacing: Metrics.sm) {
                Chip(text: Self.title(proposal), tone: .accent, symbol: "wrench.and.screwdriver")
                if model.configChangeNeedsPresence, state == nil || state == .applied {
                    Text(verbatim: Self.presenceNote)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            if proposal.changesInstructions {
                Chip(text: Self.instructionsNote, tone: .signal, symbol: "text.bubble")
            }
            if proposal.sharedWithRepository {
                Chip(text: Self.repositoryNote, tone: .signal, symbol: "arrow.triangle.branch")
            }
            ForEach(proposal.files, id: \.displayPath) { file in
                CardFact(text: file.displayPath + "  ·  " + file.summary)
            }
            ExpandableText(gate: gate, help: "Every line this change writes, as the Studio made it", expand: expand)
            Text(verbatim: Self.backupLine(proposal))
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: Self.sessionsNote)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
            actions(gate: gate, state: state)
        }
    }

    @ViewBuilder private func actions(gate: FullTextGate, state: ConfigChangeState?) -> some View {
        switch state {
        case nil:
            Button(action: apply) {
                PillLabel(title: "Apply change", symbol: "checkmark", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .disabled(!Self.canApply(gate: gate, model: model))
            .help("Writes these files on the Studio, after a backup of each")
        case .applied?:
            HStack(spacing: Metrics.sm) {
                Chip(text: "Applied", tone: .success, symbol: "checkmark")
                Button(action: undo) {
                    PillLabel(title: "Undo", symbol: "arrow.uturn.backward", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .disabled(!model.canChangeConfig)
                .help("Restores the backup where a file is still as this change wrote it")
            }
        case .undone?:
            Chip(text: "Undone", tone: .neutral, symbol: "arrow.uturn.backward")
        case .expired?:
            Chip(text: Self.expiredNote, tone: .neutral, symbol: "clock")
        }
    }

    static let presenceNote = "from a laptop: needs your presence"
    static let sessionsNote = "Sessions pick this up when they next start."
    static let instructionsNote = "Changes instructions every agent reads"
    static let repositoryNote = "Shared with the project's repository"
    static let expiredNote = "Too old to apply or undo"

    static func title(_ proposal: ConfigChangeProposalModel) -> String {
        "Proposed change · " + (proposal.files.count == 1 ? "1 file" : "\(proposal.files.count) files")
    }

    static func backupLine(_ proposal: ConfigChangeProposalModel) -> String {
        "Backup: config-backups/" + proposal.backupFolder + " in Octopod's data folder (kept 30 days)"
    }

    /// Apply works once the whole diff is drawn and a click would reach the host.
    static func canApply(gate: FullTextGate, model: AppModel) -> Bool {
        gate.allowsAction && model.canChangeConfig
    }

    func expand() {
        openedText = proposal.diff
    }

    func apply() {
        model.applyConfigChange(messageId: messageId)
    }

    func undo() {
        model.undoConfigChange(messageId: messageId)
    }
}
