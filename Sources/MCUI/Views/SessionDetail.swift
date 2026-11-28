import MCProtocol
import SwiftUI

/// The live view of one session: header, real terminal, send-text box and interrupt.
struct SessionDetail: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    let host: HostAddress?
    @FocusState private var draftFocused: Bool

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            header
            TerminalPane(sessionName: session.rawName, host: host)
                .padding(Metrics.sm)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.terminal, in: panel)
                .overlay(panel.strokeBorder(Palette.stroke, lineWidth: 1))
                .id(session.id)
            sendBar
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: session.name)
                        .font(Typography.mono.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    StatusChip(status: session.status)
                    AgentBadge(agent: session.agent)
                }
                Text(verbatim: session.task.isEmpty ? session.projectName : session.projectName + " · " + session.task)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Button(action: model.interruptSelected) {
                PillLabel(title: "Interrupt", symbol: "stop.fill", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
        }
    }

    private var sendBar: some View {
        HStack(spacing: Metrics.sm) {
            TextField("Send text to this session", text: $model.sessionDraft)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .onSubmit(model.submitSessionDraft)
                .focused($draftFocused)
                .onChange(of: draftFocused, reportFocus)
                .onDisappear(perform: endEditing)
                .padding(.horizontal, Metrics.md)
                .frame(height: Metrics.pillHeight + 4)
                .background(Palette.well, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
            Button(action: model.submitSessionDraft) {
                PillLabel(title: "Send", symbol: "arrow.up", key: "↩")
            }
            .buttonStyle(PillStyle(kind: .primary))
        }
    }

    func reportFocus() {
        model.setEditing(.sessionDraft, draftFocused)
    }

    func endEditing() {
        model.setEditing(.sessionDraft, false)
    }
}
