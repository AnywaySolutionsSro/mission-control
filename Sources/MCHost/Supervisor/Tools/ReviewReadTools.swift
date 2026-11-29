import Foundation
import MCProtocol

/// A session's changes, its diff, its artifacts' text and its pull request. It holds no tools yet.
enum ReviewReadTools {
    static let group = SupervisorToolGroup(name: "review", tools: [], guidance: "")
}
