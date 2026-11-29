import MCProtocol
import SwiftUI

/// A test of one of the user's hooks the doctor proposes (spec §15.3): the exact command as
/// the config has it, its config file, the whole sample, where and how long it runs, and that
/// it is not a sandbox. "Run test and continue" stays disabled until the command and the
/// sample are shown whole (`FullTextGate`); afterwards a chip says it ran.
struct HookTestCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: HookTestProposalModel
    /// The texts as the user opened them with "Show all".
    @State private var openedCommand: String?
    @State private var openedSample: String?

    static let title = "Proposed test · runs your hook on the Studio"
    static let folder = "Working folder: an empty temporary folder"
    static let timeout = "Timeout: 10 s, then it is stopped"
    static let notASandbox = "This is not a sandbox: the hook runs as you."
    static let button = "Run test and continue"
    static let ran = "Ran: the result follows in this thread"

    var body: some View {
        let command = FullTextGate.opened(proposal.command, openedText: openedCommand, intact: proposal.intact)
        let sample = FullTextGate.opened(proposal.sample, openedText: openedSample, intact: proposal.intact)
        ActionCardFrame {
            Chip(text: Self.title, tone: .accent, symbol: "stethoscope")
            CardFact(text: Self.headline(proposal))
            ExpandableText(gate: command, help: "The command, exactly as your config has it") { openedCommand = proposal.command }
            CardFact(text: "From " + proposal.source)
            Text("Sample input (stdin)")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
            ExpandableText(gate: sample, help: "The JSON the hook reads on stdin") { openedSample = proposal.sample }
            CardFact(text: Self.folder)
            CardFact(text: Self.timeout)
            Label(Self.notASandbox, systemImage: "exclamationmark.triangle")
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.warning)
            if model.hasRunHookTest(messageId: messageId, proposal: proposal) {
                Chip(text: Self.ran, tone: .success, symbol: "checkmark")
            } else {
                Button(action: run) {
                    PillLabel(title: Self.button, symbol: "play", key: nil)
                }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .disabled(!Self.isRunnable(model: model, messageId: messageId, proposal: proposal, command: command, sample: sample))
                .help("Runs this command on the Studio with the sample on stdin; the doctor then reads the result")
            }
        }
    }

    /// "Codex · PostToolUse".
    static func headline(_ proposal: HookTestProposalModel) -> String {
        (proposal.agent == .codex ? "Codex" : "Claude Code") + " · " + proposal.event
    }

    /// The button works once both texts are drawn whole and the model may run the test.
    static func isRunnable(
        model: AppModel, messageId: UUID, proposal: HookTestProposalModel, command: FullTextGate, sample: FullTextGate
    ) -> Bool {
        command.allowsAction && sample.allowsAction && model.canRunHookTest(messageId: messageId, proposal: proposal)
    }

    func run() {
        model.runHookTest(messageId: messageId, proposal: proposal)
    }
}
