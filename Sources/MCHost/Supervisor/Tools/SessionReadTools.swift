import Foundation
import MCProtocol

/// Live session state, activity and agents. It holds no tools yet.
enum SessionReadTools {
    static let group = SupervisorToolGroup(name: "sessions", tools: [], guidance: "")
}
