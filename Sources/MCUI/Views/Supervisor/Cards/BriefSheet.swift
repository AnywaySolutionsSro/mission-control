import MCProtocol
import SwiftUI

/// The start sheet of a proposed session (spec §6.1): the brief pre-filled, its title, prompt,
/// mode and place editable; the workflow, step, agent, model and effort shown as they are.
/// Start (⌘↩) starts it: unedited, as the card would; edited, the Studio first checks and
/// stores the edit, then it starts that stored version, with Touch ID on a laptop for it.
/// Escape closes it and starts nothing. The user opens it ("Edit…"); it never opens by itself.
struct BriefSheet: View {
    @Bindable var model: AppModel
    let draft: BriefSheetDraft

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text("Start a proposed session")
                .font(Typography.headline)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: Self.facts(draft))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Title", text: field(\.title))
                .textFieldStyle(.roundedBorder)
            TextEditor(text: field(\.prompt))
                .font(Font(CardTextLayout.font))
                .frame(minHeight: 160, maxHeight: 320)
                .scrollContentBackground(.hidden)
                .padding(Metrics.xs)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            HStack(spacing: Metrics.md) {
                Picker("Mode", selection: field(\.mode)) {
                    Text("Plan").tag(PermissionMode.plan)
                    Text("Rules engine").tag(PermissionMode.rules)
                }
                .fixedSize()
                Picker("Works in", selection: field(\.isolation)) {
                    Text("Own worktree").tag(SessionIsolation.worktree)
                    Text("Same checkout").tag(SessionIsolation.sameCheckout)
                }
                .fixedSize()
            }
            if let refusal = current.refusal ?? Self.refusal(current) {
                Label(refusal, systemImage: "exclamationmark.triangle")
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.danger)
            }
            HStack {
                Text(verbatim: current.submitting ? Self.checkingText : Self.editNote(current))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                Spacer(minLength: Metrics.sm)
                Button(action: model.closeBriefSheet) {
                    PillLabel(title: "Cancel", symbol: nil, key: AssistantKeys.hint(for: .cancel, in: .briefSheet))
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .keyboardShortcut(AssistantKeys.keyboardShortcut(for: .cancel, in: .briefSheet))
                Button(action: model.startBriefSheet) {
                    PillLabel(title: "Start session", symbol: "play.fill", key: AssistantKeys.hint(for: .startBrief, in: .briefSheet))
                }
                .buttonStyle(PillStyle(kind: .primary))
                .keyboardShortcut(AssistantKeys.keyboardShortcut(for: .startBrief, in: .briefSheet))
                .disabled(current.revised == nil || current.submitting || model.connection != .connected)
            }
        }
        .disabled(current.submitting)
        .padding(Metrics.xl)
        .frame(width: 560)
        .background(Palette.canvas)
    }

    /// The sheet as the model holds it (the draft it opened with, in a preview).
    private var current: BriefSheetDraft {
        model.assistantCards.briefSheet ?? draft
    }

    static let checkingText = "The Studio is checking your version…"

    private func field<Value>(_ path: WritableKeyPath<BriefSheetDraft, Value>) -> Binding<Value> {
        Binding(get: { model.assistantCards.briefSheet?[keyPath: path] ?? draft[keyPath: path] }, set: { value in
            var next = model.assistantCards.briefSheet ?? draft
            next[keyPath: path] = value
            model.updateBriefSheet(next)
        })
    }

    /// What stays the brief's: its workflow, agent, model, effort and step.
    static func facts(_ draft: BriefSheetDraft) -> String {
        let facts = BriefCardModel.facts(of: draft.original)
        return [draft.original.workflow.rawValue, facts[0], facts[1]].joined(separator: " · ")
            + (draft.original.effort.map { " · " + SupervisorText.idLine($0) } ?? "")
    }

    static func refusal(_ draft: BriefSheetDraft) -> String? {
        draft.revised == nil ? "A title is 1 to \(BoardLimits.briefTitleBytes) bytes and a prompt 1 to \(BoardLimits.promptBytes)." : nil
    }

    static func editNote(_ draft: BriefSheetDraft) -> String {
        draft.revised == draft.original ? "Unchanged: starts as proposed." : "Edited: the Studio checks it before it starts."
    }
}
