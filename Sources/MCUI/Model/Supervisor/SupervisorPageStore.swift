import Foundation
import Observation

/// What the Supervisor page's first column shows: the goals board or the memory view.
public enum SupervisorPageTab: String, CaseIterable, Sendable, Identifiable {
    case goals, memory

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .goals: "Goals"
        case .memory: "Memory"
        }
    }
}

/// The Supervisor page's own state (⌘4): which tab the first column shows, the memory view's
/// notes and filters, and a "Start the next step" from the palette that waits for the board.
@MainActor
@Observable
public final class SupervisorPageStore {
    public internal(set) var tab: SupervisorPageTab = .goals
    public let memory = MemoryStore()
    /// ⌘K "Start the next step" asked before the board arrived: done once it is here.
    @ObservationIgnored var wantsNextStep = false

    public init() {}
}
