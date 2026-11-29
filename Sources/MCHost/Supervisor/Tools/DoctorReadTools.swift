import Foundation

/// The doctor's read tools over the agents' setup (spec §15.2): offered to the doctor run
/// only (ruling R20). It holds no tools yet.
enum DoctorReadTools {
    static let group = SupervisorToolGroup(name: "doctor", tools: [], guidance: "")
}
