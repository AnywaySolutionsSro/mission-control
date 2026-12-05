import CoreGraphics
import Foundation
import Observation

/// Whether the sidebar stays open, persisted in `UserDefaults`. Unset reads as not pinned.
public struct SidebarPreferences: @unchecked Sendable {
    static let keepOpenKey = "MissionControl.keepSidebarOpen"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var keepsSidebarOpen: Bool {
        defaults.bool(forKey: Self.keepOpenKey)
    }

    public func save(keepsSidebarOpen: Bool) {
        defaults.set(keepsSidebarOpen, forKey: Self.keepOpenKey)
    }
}

/// The sidebar's width: a compact rail that expands while the pointer rests on it, or
/// the full sidebar when pinned open.
///
/// Hover changes settle after a short delay (enter, then exit), so a pointer crossing
/// the rail on its way somewhere else does not make it flicker. While hover-expanded the
/// sidebar overlays the content; only pinning gives it its full width in the layout.
///
/// Unpinning while the pointer is on the sidebar keeps that width until the sidebar
/// collapses (`holdsSlot`): the content then moves once, with the sidebar, and never
/// slides under it while it is still open (FEEL1).
@MainActor
@Observable
public final class SidebarLayout {
    /// How long the pointer must stay in (or out) before the sidebar expands (or collapses).
    public struct Delays: Equatable, Sendable {
        public var enter: Duration
        public var exit: Duration

        public init(enter: Duration, exit: Duration) {
            self.enter = enter
            self.exit = exit
        }

        public static let standard = Delays(enter: .milliseconds(120), exit: .milliseconds(300))
    }

    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public private(set) var isPinned: Bool
    public private(set) var isHoverExpanded = false
    /// Unpinned while the pointer was on it: the sidebar keeps its full width in the layout
    /// until it collapses.
    public private(set) var holdsSlot = false
    /// The pointer is on the sidebar, or on a project's sessions popover beside it.
    public var isPointerInside: Bool { isPointerOnSidebar || isPointerOnPeek }
    @ObservationIgnored private var isPointerOnSidebar = false
    @ObservationIgnored private var isPointerOnPeek = false
    @ObservationIgnored let delays: Delays
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private let persist: (Bool) -> Void
    /// The hover change waiting out its delay, if any.
    @ObservationIgnored private(set) var pendingHover: Task<Void, Never>?

    public init(
        isPinned: Bool = false,
        delays: Delays = .standard,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        persist: @escaping (Bool) -> Void = { _ in }
    ) {
        self.isPinned = isPinned
        self.delays = delays
        self.sleep = sleep
        self.persist = persist
    }

    /// A layout that starts from, and saves to, `preferences`.
    public convenience init(preferences: SidebarPreferences, delays: Delays = .standard) {
        self.init(isPinned: preferences.keepsSidebarOpen, delays: delays, persist: preferences.save(keepsSidebarOpen:))
    }

    /// Whether the full sidebar shows (pinned, or hovered).
    public var isExpanded: Bool { isPinned || isHoverExpanded }

    /// Expanded over the content rather than beside it.
    public var isOverlaying: Bool { isHoverExpanded && !reservesFullWidth }

    /// The sidebar's drawn width.
    public var width: CGFloat { isExpanded ? Metrics.sidebarWidth : Metrics.sidebarRailWidth }

    /// The full width is the sidebar's in the layout: pinned, or unpinned and not yet
    /// collapsed (`holdsSlot`). Hover alone never pushes the content.
    public var reservesFullWidth: Bool { isPinned || holdsSlot }

    /// The width the sidebar takes in the layout.
    public var reservedWidth: CGFloat { reservesFullWidth ? Metrics.sidebarWidth : Metrics.sidebarRailWidth }

    /// The pointer entered or left the sidebar. Settles after the matching delay, unless
    /// the pointer changes its mind first.
    public func setPointerInside(_ inside: Bool) {
        isPointerOnSidebar = inside
        pointerMoved()
    }

    /// The pointer entered or left a project's sessions popover: the sidebar stays open
    /// while the pointer is on it, as if it were part of the sidebar.
    public func setPeekHovered(_ inside: Bool) {
        isPointerOnPeek = inside
        pointerMoved()
    }

    private func pointerMoved() {
        let inside = isPointerInside
        pendingHover?.cancel()
        pendingHover = nil
        guard inside != isHoverExpanded else { return }
        let delay = inside ? delays.enter : delays.exit
        pendingHover = Task { [sleep] in
            do {
                try await sleep(delay)
                // A sleep that finished just before the cancel must not win.
                try Task.checkCancellation()
            } catch {
                return
            }
            self.settle(inside)
        }
    }

    private func settle(_ inside: Bool) {
        isHoverExpanded = inside
        holdsSlot = holdsSlot && inside
        pendingHover = nil
    }

    public func togglePin() {
        setPinned(!isPinned)
    }

    /// Pins or unpins and saves the choice (unless `saving` is false: the laptop
    /// benchmark's toggles). Unpinning keeps the sidebar open only while the pointer is on
    /// it, and keeps its width in the layout until then (`holdsSlot`).
    public func setPinned(_ pinned: Bool, saving: Bool = true) {
        pendingHover?.cancel()
        pendingHover = nil
        holdsSlot = !pinned && isPointerInside && (isPinned || holdsSlot)
        isPinned = pinned
        isHoverExpanded = isPointerInside
        if saving { persist(pinned) }
    }
}
