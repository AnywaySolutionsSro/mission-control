import MCProtocol
import SwiftUI

/// Settings › Supervisor › Brain: what answers for the Supervisor. It is always its own API
/// key (assistant spec §16.1): never the Claude or Codex subscription the sessions use.
/// Nothing here is a choice; it says which model does what and what that costs.
struct SupervisorBrainCard: View {
    var body: some View {
        SettingsCard(title: "Brain") {
            SettingsNote(symbol: "key", text: Self.source)
            SettingsNote(symbol: "cpu", text: Self.models)
            SettingsNote(symbol: "text.bubble", text: Self.streaming)
        }
    }

    static let source = "The supervisor answers from its own API key, within the monthly cap below. It never uses your Claude or Codex subscription."
    static let models = "Summaries and scheduled ideas use Haiku; chat, the doctor, ideas you ask for and briefings use Sonnet."
    static var streaming: String {
        "Answers show as they are written. To stop the answer to your message, press \(AppModel.stopHint). New conversation starts a thread afresh."
    }
}

extension SupervisorSpendCard {
    /// Today's unattended work against its daily limits, or nil from an older Studio.
    static func today(_ budget: SupervisorBudget) -> String? {
        guard let today = budget.today else { return nil }
        let scheduled = String(format: "$%.2f of $%.2f", today.scheduledUSD, today.scheduledCeilingUSD)
        return "Unattended today: \(scheduled) on scheduled runs · \(today.wakes) of \(today.maxWakes) wakes"
    }
}
