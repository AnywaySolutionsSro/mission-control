import Foundation
import Observation

/// Which project's sessions popover is open beside the sidebar: the one whose row the
/// pointer rests on, kept open while the pointer travels onto the popover itself.
///
/// Opening waits a little longer than the sidebar's own hover, so a pointer sweeping down
/// the projects does not flash a popover for each; closing waits too, so the pointer can
/// cross the gap between the row and the popover.
@MainActor
@Observable
public final class SidebarPeek {
    public struct Delays: Equatable, Sendable {
        public var open: Duration
        public var close: Duration

        public init(open: Duration, close: Duration) {
            self.open = open
            self.close = close
        }

        public static let standard = Delays(open: .milliseconds(380), close: .milliseconds(220))
    }

    /// The project whose popover is open, if any.
    public private(set) var projectPath: String?
    @ObservationIgnored private var hoveredRow: String?
    @ObservationIgnored private var isOnPopover = false
    @ObservationIgnored let delays: Delays
    @ObservationIgnored private let sleep: SidebarLayout.Sleep
    /// The change waiting out its delay, if any.
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    public init(delays: Delays = .standard, sleep: @escaping SidebarLayout.Sleep = { try await Task.sleep(for: $0) }) {
        self.delays = delays
        self.sleep = sleep
    }

    /// The pointer entered or left a project's row.
    public func hoverRow(_ path: String, inside: Bool) {
        if inside {
            hoveredRow = path
        } else if hoveredRow == path {
            hoveredRow = nil
        }
        reschedule()
    }

    /// The pointer entered or left the open popover.
    public func hoverPopover(_ inside: Bool) {
        isOnPopover = inside
        reschedule()
    }

    /// Closes at once: a session was picked, or the popover was dismissed.
    public func dismiss() {
        pending?.cancel()
        pending = nil
        hoveredRow = nil
        isOnPopover = false
        projectPath = nil
    }

    /// What should be open: the popover under the pointer stays, else the hovered row's.
    private func reschedule() {
        pending?.cancel()
        pending = nil
        let target = isOnPopover ? projectPath : hoveredRow
        guard target != projectPath else { return }
        let delay = target == nil ? delays.close : delays.open
        pending = Task { [sleep] in
            do {
                try await sleep(delay)
                try Task.checkCancellation()
            } catch {
                return
            }
            self.settle(target)
        }
    }

    private func settle(_ target: String?) {
        projectPath = target
        pending = nil
    }
}
