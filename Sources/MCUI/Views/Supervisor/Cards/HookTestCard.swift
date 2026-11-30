import MCProtocol
import SwiftUI

/// A test of one of the user's hooks the doctor proposes (spec §15.3): the command as the
/// config has it (anything shaped like a secret redacted), its config file and whether that is
/// a project's, the whole sample, where and how long it runs, and that it is not a sandbox.
/// "Run test and continue" stays disabled until the command and the sample are shown whole
/// (`FullTextGate`). While the host runs it the card says so; it says it ran only when the
/// host marked it (`started`).
struct HookTestCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: HookTestProposalModel
    /// The texts as the user opened them with "Show all".
    @State private var openedCommand: String?
    @State private var openedSample: String?

    static let title = "Proposed test · runs your hook on the Studio"
    static let folder = "Working folder: an empty temporary folder"
    static let timeout = "Timeout: \(HookTestLimits.timeoutSeconds) s, then it is stopped"
    static let projectFile = "This command comes from the project's files, not your settings."
    static let realPaths = "Paths in the sample are real: the hook may act on them. Its cwd becomes the working folder."
    static let running = "Running on the Studio…"
    static let notASandbox = "This is not a sandbox: the hook runs as you."
    static let button = "Run test and continue"
    static let ran = "Ran: the result follows in this thread"

    var body: some View {
        let command = FullTextGate.opened(proposal.command, openedText: openedCommand, intact: proposal.intact)
        let sample = FullTextGate.opened(proposal.sample, openedText: openedSample, intact: proposal.intact)
        ActionCardFrame {
            Chip(text: Self.title, tone: .accent, symbol: "stethoscope")
            CardFact(text: Self.headline(proposal))
            ExpandableText(gate: command, help: "The command, exactly as your config has it", expand: openCommand)
            CardFact(text: "From " + proposal.source)
            if proposal.projectFile {
                Label(Self.projectFile, systemImage: "folder.badge.questionmark")
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.warning)
            }
            Text("Sample input (stdin)")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
            ExpandableText(gate: sample, help: "The JSON the hook reads on stdin", expand: openSample)
            Text(Self.realPaths)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            CardFact(text: Self.folder)
            CardFact(text: Self.timeout)
            Label(Self.notASandbox, systemImage: "exclamationmark.triangle")
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.warning)
            if proposal.ran {
                Chip(text: Self.ran, tone: .success, symbol: "checkmark")
            } else if model.isRunningHookTest(messageId) {
                Chip(text: Self.running, tone: .neutral, symbol: "hourglass")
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

    /// "Show all" on the command: the card keeps the text it opened (its state).
    func openCommand() {
        openedCommand = proposal.command
    }

    /// "Show all" on the sample.
    func openSample() {
        openedSample = proposal.sample
    }
}
