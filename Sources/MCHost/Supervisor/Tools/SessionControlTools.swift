import Foundation
import MCProtocol

/// The session control proposal (interrupt, compact, model, stop a task, resume). It holds no tools yet.
enum SessionControlTools {
    static let group = SupervisorToolGroup(name: "sessionControl", tools: [], guidance: "")
}
