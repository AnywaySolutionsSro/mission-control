import MCHost
import MCProtocol
import SwiftUI

/// What each kind means, for its switch.
enum AttentionKindText {
    static func detail(_ kind: AttentionKind) -> String {
        switch kind {
        case .approval: "A decision is waiting for Approve or Deny."
        case .question: "A session waits for your answer."
        case .errored: "A turn failed or the session crashed."
        case .loginRequired: "The agent has to log in again."
        case .limitReached: "A usage or rate limit stopped the session."
        case .needsTerminal: "A session is on a screen only the terminal can answer."
        case .finished: "A turn ended and its result is ready to review."
        case .stuck: "A session has been working with no update for a while."
        }
    }
}

/// Settings → Notifications on this Mac: a switch per kind, and the stuck threshold.
struct AttentionNotificationCard: View {
    let settings: AttentionSettings

    var body: some View {
        SettingsCard(title: "Notify me about") {
            ForEach(AttentionKind.allCases, id: \.self) { kind in
                SettingsRow(title: kind.title, detail: AttentionKindText.detail(kind)) {
                    SettingsSwitch(isOn: isOn(kind))
                }
            }
            SettingsRow(
                title: "Stuck after",
                detail: "A working session with no update for this long counts as stuck."
            ) {
                Stepper(value: minutes, in: AppPreferences.stuckMinutesRange) {
                    Text(verbatim: "\(settings.stuckMinutes) min")
                        .font(Typography.numeric)
                        .foregroundStyle(Palette.textPrimary)
                }
                .fixedSize()
            }
        }
    }

    func isOn(_ kind: AttentionKind) -> Binding<Bool> {
        Binding(get: { settings.notifies(kind) }, set: { settings.setNotifies(kind, $0) })
    }

    var minutes: Binding<Int> {
        Binding(get: { settings.stuckMinutes }, set: { settings.setStuckMinutes($0) })
    }
}

/// The ntfy switches per kind, inside the phone push card.
struct NtfyKindRows: View {
    @Binding var draft: HostSettingsDraft

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: "Push for")
            ForEach(AttentionKind.allCases, id: \.self) { kind in
                HStack {
                    Text(verbatim: kind.title)
                        .font(Typography.body)
                        .foregroundStyle(Palette.textPrimary)
                    Spacer(minLength: Metrics.md)
                    SettingsSwitch(isOn: isOn(kind))
                }
            }
            SettingsNote(symbol: "lock.fill", text: "Pushes carry the project and the kind only, never a command.")
        }
    }

    func isOn(_ kind: AttentionKind) -> Binding<Bool> {
        Binding(
            get: { draft.ntfyKinds.contains(kind) },
            set: { on in
                if on { draft.ntfyKinds.insert(kind) } else { draft.ntfyKinds.remove(kind) }
            }
        )
    }
}
