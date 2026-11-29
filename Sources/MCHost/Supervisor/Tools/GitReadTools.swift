import Foundation
import MCProtocol

/// Read-only git: history, diffs and branches of the run's project. It holds no tools yet.
enum GitReadTools {
    static let group = SupervisorToolGroup(name: "git", tools: [], guidance: "")
}
