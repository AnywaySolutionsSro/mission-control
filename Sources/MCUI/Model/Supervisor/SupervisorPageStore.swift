import CoreGraphics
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
/// notes and filters, a "Start the next step" from the palette that waits for the board, and
/// what the user asked of the side columns (`SupervisorPageLayout`).
@MainActor
@Observable
public final class SupervisorPageStore {
    public internal(set) var tab: SupervisorPageTab = .goals
    public let memory = MemoryStore()
    /// ⌘K "Start the next step" asked before the board arrived: done once it is here.
    @ObservationIgnored var wantsNextStep = false
    /// Goals hidden, or a column shown over the thread (`AppModel+SupervisorColumns`).
    public internal(set) var columnsState = SupervisorColumnsState()
    /// The page's width as last laid out; 0 before it was.
    public internal(set) var width: CGFloat = 0
    /// A goal's or note's text kept while its column is hidden: it holds no keyboard until the
    /// column shows again.
    @ObservationIgnored var editorsKeptHidden = false
    /// Saves the user's "goals hidden" (`AppPreferences.supervisorGoalsHidden`).
    @ObservationIgnored var saveGoalsCollapsed: (Bool) -> Void = { _ in }

    public init() {}

    /// The page's columns at its current width.
    public var columns: SupervisorPageLayout.Columns {
        SupervisorPageLayout.columns(width: width, state: columnsState)
    }

    /// Starts from the saved "goals hidden" and saves each change with `save`.
    public func useGoalsColumnPreference(collapsed: Bool, save: @escaping (Bool) -> Void) {
        columnsState.goalsCollapsed = collapsed
        saveGoalsCollapsed = save
    }
}
