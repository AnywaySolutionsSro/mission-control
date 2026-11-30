import Foundation
import MCProtocol

/// Settings › Supervisor › "Is it helping?" (assistant spec §11): the host counts the last
/// seven days from what it stores (`HelpingReport`); this client only asks and shows.
extension AppModel {
    /// Whether the host answers `supervisorHelping`.
    public var hostServesHelping: Bool { hostFeatures.contains(.supervisorHelping) }

    /// Asks the host for the last seven days' counts; nothing with an older host.
    public func requestSupervisorHelping() {
        _ = sendAssistant(.supervisorHelping)
    }
}
