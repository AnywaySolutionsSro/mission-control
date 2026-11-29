import Foundation

/// The doctor's proposals (spec §15.3–15.4): a hook test the user runs, a config change the
/// user applies. Offered to the doctor run only (ruling R20). It holds no tools yet.
enum DoctorProposalTools {
    static let group = SupervisorToolGroup(name: "doctorProposal", tools: [], guidance: "")
}
