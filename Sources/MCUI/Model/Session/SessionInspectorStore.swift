import Foundation
import Observation

/// One collapsible part of the session inspector, in the order it shows.
public enum InspectorSection: String, CaseIterable, Sendable, Identifiable {
    case agents, plan, changes, artifacts, ports, usage, mcp

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .agents: "Agents"
        case .plan: "Plan"
        case .changes: "Changes"
        case .artifacts: "Artifacts"
        case .ports: "Ports"
        case .usage: "Context and usage"
        case .mcp: "MCP servers"
        }
    }

    public var symbol: String {
        switch self {
        case .agents: "person.2"
        case .plan: "checklist"
        case .changes: "arrow.triangle.branch"
        case .artifacts: "shippingbox"
        case .ports: "network"
        case .usage: "gauge.with.dots.needle.50percent"
        case .mcp: "server.rack"
        }
    }
}

/// The open session's inspector and notices (SES1): whether the inspector shows, the
/// sections folded away, the header's last fit and the notices the user put away.
@MainActor
@Observable
public final class SessionInspectorStore {
    /// Shown on a wide session, or shown over a narrow one (`AppModel+SessionInspector`).
    public internal(set) var state = SessionInspectorState()
    /// The session view's width class as last laid out; nil before any was. A new session's
    /// view starts from it, so its first frame already has the right header and column.
    public internal(set) var widthClass: SessionWidthClass?
    /// Sections folded away (for this run of the app).
    public internal(set) var collapsed: Set<InspectorSection> = []
    /// Notices put away, by session (for this run of the app). A notice that changes (another
    /// server, a later reset) is a new one and shows again.
    var dismissedNotices: [String: [SessionBanner]] = [:]
    /// Saves the user's "inspector shown" (`AppPreferences.sessionInspectorShown`).
    @ObservationIgnored var saveShown: (Bool) -> Void = { _ in }

    public init() {}

    /// The inspector's place at the last width class (narrow before one is known).
    public var placement: SessionInspectorLayout.Placement {
        SessionInspectorLayout.placement(isWide: widthClass?.isWide ?? false, state: state)
    }

    /// Starts from the saved "inspector shown" and saves each change with `save`.
    public func useShownPreference(_ shown: Bool, save: @escaping (Bool) -> Void) {
        state.isShown = shown
        saveShown = save
    }

    public func isCollapsed(_ section: InspectorSection) -> Bool {
        collapsed.contains(section)
    }

    /// Folds `section` away, or opens it again.
    public func toggle(_ section: InspectorSection) {
        if collapsed.contains(section) {
            collapsed.remove(section)
        } else {
            collapsed.insert(section)
        }
    }

    /// The notices put away in `sessionId`.
    func dismissed(in sessionId: String) -> [SessionBanner] {
        dismissedNotices[sessionId] ?? []
    }
}
