import MCProtocol
import SwiftUI

/// The live view of one session: header, real terminal, send-text box and interrupt.
struct SessionDetail: View {
    @Bindable var model: AppModel
    let session: SessionRowModel
    let host: HostAddress?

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
        }
        .onChange(of: session.id, initial: true, refreshChangeCount)
    }

    func refreshChangeCount() {
        model.refreshChangeCount(sessionId: session.id)
    }

    func openReview() {
        model.openReview(sessionId: session.id)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: session.name)
                        .font(Typography.mono.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                        .fixedSize()
                    StatusChip(status: session.status).fixedSize()
                    AgentBadge(agent: session.agent).fixedSize()
                    PermissionBadge(mode: session.permissionMode)
                }
                Text(verbatim: session.task.isEmpty ? session.projectName : session.projectName + " · " + session.task)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            if model.endingSessionId == session.id {
                Text("End this session?")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                Button(action: model.cancelEnd) {
                    PillLabel(title: "Cancel", symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                Button(action: model.confirmEnd) {
                    PillLabel(title: "End session", symbol: "xmark.circle.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .deny))
            } else {
                Button(action: openReview) {
                    PillLabel(title: model.reviewButtonTitle(sessionId: session.id), symbol: "doc.text.magnifyingglass", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .help("The session's changes: full diff and files")
                Button(action: model.interruptSelected) {
                    PillLabel(title: "Interrupt", symbol: "stop.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .disabled(!session.canInterrupt)
                .help("Stop the agent's current task (Escape); the session stays")
                Button(action: model.requestEndSelected) {
                    PillLabel(title: "End session", symbol: "xmark.circle", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .help("Stop the agent and close the session")
            }
        }
    }
}
