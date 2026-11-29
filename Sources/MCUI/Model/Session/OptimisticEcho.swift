import Foundation
import MCProtocol

/// The user's bubble drawn the moment Return is pressed (spec §8a.1): a local user row keyed
/// by the message's `clientId`, the id the drivers give the user item they record for it.
/// The host's item then takes the row over in place (`TimelineStore.setEchoes`), and a row
/// still unconfirmed after `unconfirmedAfter` says "Sending…" (`PendingPhase.sending`).
public enum OptimisticEcho {
    public static let unconfirmedAfter: TimeInterval = 2

    /// The echo of `text` sent under `clientId` at `now`.
    public static func item(clientId: UUID, text: String, at now: Date) -> TimelineItem {
        TimelineItem(id: clientId.uuidString.lowercased(), at: now, kind: .userMessage(text: text))
    }
}
