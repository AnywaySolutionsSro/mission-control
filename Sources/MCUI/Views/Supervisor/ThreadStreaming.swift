import MCProtocol
import SwiftUI

/// The reply the Supervisor is writing, under a thread's messages: its text so far as plain
/// text (the whole reply, rendered, takes its place at the end), the key that stops it
/// (from `ShortcutCatalog`) and what it is doing. Only
/// this row reads the draft, so a delta redraws it alone.
struct ThreadDraftRow: View {
    let draft: ThreadDraftModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                if !draft.text.isEmpty {
                    Text(verbatim: SupervisorText.multiline(draft.text, maxLength: SupervisorText.Limits.message))
                        .font(Typography.body)
                        .foregroundStyle(Palette.textPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, Metrics.md + 2)
                        .padding(.vertical, Metrics.sm + 2)
                        .flatLayer(BubbleShape.assistant())
                }
                HStack(spacing: Metrics.xs) {
                    KeyCap(label: AppModel.stopHint)
                    Text("stops it")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
                .padding(.horizontal, Metrics.xs)
                if let activity = draft.activity {
                    Label {
                        Text(verbatim: activity).lineLimit(1)
                    } icon: {
                        ProgressView().controlSize(.mini)
                    }
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.xs)
                }
            }
            Spacer(minLength: Metrics.xxl)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("The supervisor is answering")
    }
}

/// "New conversation" for a thread: the messages so far stay stored but are no longer shown
/// or sent. Disabled while the Supervisor answers there, and absent with an older Studio.
struct NewConversationButton: View {
    let model: AppModel
    let thread: String

    var body: some View {
        if ClientMessage.newSupervisorConversation(thread: thread).isServed(by: model.hostFeatures) {
            Button(action: start) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textTertiary)
            .disabled(!model.canStartNewSupervisorConversation(in: thread))
            .help("New conversation: start afresh; earlier messages are kept but no longer sent")
            .accessibilityLabel("New conversation")
        }
    }

    func start() {
        model.startNewSupervisorConversation(in: thread)
    }
}
