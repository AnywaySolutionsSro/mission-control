import Foundation
import MCProtocol

/// The Studio's health and its listening ports. It holds no tools yet.
enum StudioReadTools {
    static let group = SupervisorToolGroup(name: "studio", tools: [], guidance: "")
}
