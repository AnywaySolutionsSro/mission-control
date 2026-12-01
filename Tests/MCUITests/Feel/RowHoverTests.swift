import SwiftUI
import Testing
@testable import MCUI

/// FEEL4: rows passing under a still pointer while the conversation scrolls change only
/// their own hover. `HoverReader` keeps the pointer in its own `@State` Bool: it holds no
/// observed object (the sidebar's `SidebarPointer` among them), so a row's hover is never a
/// write that other views observe or that starts a transaction for the whole window.
///
/// Synthetic pointer events do not reach a test window's hover tracking (FEEL2, FEEL3), so
/// these tests check what a hover can write rather than driving the pointer. The write
/// itself (`HoverWrite`) is tested in `ObservedWriteTests`.
@MainActor
struct RowHoverTests {
    /// The types of `view`'s own state (`@State`; SwiftUI keeps an observed object's as
    /// `LazyState`).
    static func stateTypes(of view: Any) -> [String] {
        Mirror(reflecting: view).children
            .map { String(describing: type(of: $0.value)) }
            .filter { $0.hasPrefix("State<") || $0.hasPrefix("LazyState<") }
    }

    @Test func aRowsHoverIsItsOwnPlainState() {
        let reader = HoverReader { isHovered in Text(verbatim: isHovered ? "Over" : "Away") }
        let own = Self.stateTypes(of: reader)
        #expect(own.count == 1 && own.allSatisfy { $0.hasSuffix("State<Bool>") }, "\(own)")
        // The check sees an observed pointer where there is one: the sidebar's own surface.
        let sidebar = SidebarHoverSurface(target: .connection, highlight: .none) { Text(verbatim: "Studio") }
        #expect(Self.stateTypes(of: sidebar).contains("LazyState<SidebarPointer>"))
    }
}
