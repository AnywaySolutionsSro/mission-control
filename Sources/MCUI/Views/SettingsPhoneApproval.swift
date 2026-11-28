import MCHost
import SwiftUI

/// "Approve from phone": the switch, what the phone may and may not approve, and a test
/// push that proves the round trip without deciding anything.
struct PhoneApprovalCard: View {
    let host: HostSettings
    @Binding var draft: HostSettingsDraft

    var body: some View {
        SettingsCard(title: "Approve from phone") {
            SettingsRow(
                title: "Approve from phone",
                detail: "Adds Approve and Deny buttons to the push. Sent when no Mac is connected, or after 2 minutes unanswered."
            ) {
                SettingsSwitch(isOn: $draft.phoneApprovals)
                    .disabled(!draft.ntfyEnabled)
            }
            VStack(alignment: .leading, spacing: Metrics.sm) {
                SettingsNote(
                    symbol: "checkmark.shield.fill",
                    text: "Can approve: short commands the rules rate low or medium risk, shown in full in the push, that stay inside the project."
                )
                SettingsNote(
                    symbol: "hand.raised.fill",
                    text: "Deny only: secrets, anything outside the project, push or deploy, destructive commands. Open the laptop to approve those."
                )
                SettingsNote(
                    symbol: "key.fill",
                    text: "Each button is a signed, single-use token that expires after 10 minutes. The signing key stays in this Mac’s Keychain."
                )
            }
            HStack(spacing: Metrics.md) {
                let line = Self.line(test: host.phoneTest, canTest: host.canTestPhone)
                SettingsNote(symbol: line.symbol, text: line.text, color: line.color)
                Spacer(minLength: Metrics.md)
                Button(action: test) {
                    PillLabel(title: "Send Test Push", symbol: "paperplane.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .fixedSize()
                .disabled(!host.canTestPhone)
            }
        }
        .opacity(draft.ntfyEnabled ? 1 : 0.55)
    }

    static func line(test: HostSettings.PhoneTest?, canTest: Bool) -> (symbol: String, text: String, color: Color) {
        switch test {
        case .waiting:
            return ("hourglass", "Test push sent. Tap Verify on your phone.", Palette.textSecondary)
        case .finished(.verified):
            return ("checkmark.circle.fill", "Verified: the phone’s tap reached this Mac and its signature checked out.", Palette.success)
        case .finished(.timedOut):
            return ("clock.fill", "No tap arrived within 2 minutes.", Palette.warning)
        case .finished(.notSent):
            return ("xmark.octagon.fill", "The ntfy server didn’t accept the test push.", Palette.danger)
        case .finished(.unavailable):
            return ("xmark.octagon.fill", "Phone approvals aren’t running. See Console (MissionControl › host).", Palette.danger)
        case nil:
            let text = canTest
                ? "The test approves nothing: it only checks the round trip."
                : "Turn this on and save to send a test push."
            return ("paperplane", text, Palette.textTertiary)
        }
    }

    func test() {
        Task { await host.runPhoneTest() }
    }
}
