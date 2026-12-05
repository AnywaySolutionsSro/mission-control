import SwiftUI

/// An element of the sidebar that answers the pointer, named so a preview or snapshot can
/// show it hovered without a pointer.
enum SidebarHoverTarget: Hashable {
    case area(AppArea)
    case project(String)
    case session(String)
    case pin
    case lock
    case theme
    case connection
}

/// What sits behind a hoverable element: the row's tint (the whole row, or the icon's tile
/// in the rail), or nothing, when the element paints its own `SidebarHoverWash`.
enum SidebarHoverHighlight: Equatable {
    case row(isSelected: Bool, isExpanded: Bool)
    case none
}

/// The hover look as plain values, so it can be checked without rendering.
enum SidebarHoverLook {
    /// The row's base tint: the accent while selected, a soft neutral while hovered.
    static func fill(isSelected: Bool, isHovered: Bool) -> Color {
        if isSelected { return Palette.accentSoft }
        return isHovered ? Palette.neutralSoft : .clear
    }

    /// The selected row keeps its accent and only lifts a little on hover.
    static func lift(isSelected: Bool, isHovered: Bool) -> Color {
        isSelected && isHovered ? Palette.neutralSoft : .clear
    }

    /// The highlight's width: the whole row, or the icon's tile in the rail.
    static func width(isExpanded: Bool) -> CGFloat? {
        isExpanded ? nil : Metrics.sidebarRailItem
    }
}

extension EnvironmentValues {
    /// True inside a sidebar element while the pointer is over it.
    @Entry var sidebarHovered = false
    /// Elements shown hovered regardless of the pointer (previews and snapshots).
    @Entry var sidebarHoverPreview: Set<SidebarHoverTarget> = []
}

/// A colour that brightens while its sidebar element is hovered: secondary text to primary.
struct SidebarInk: ShapeStyle {
    let rest: Color
    var hovered: Color = Palette.textPrimary

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.sidebarHovered ? hovered : rest
    }
}

/// A soft wash over a tile (the connection) while its element is hovered.
struct SidebarHoverWash: View {
    let cornerRadius: CGFloat
    @Environment(\.sidebarHovered) private var isHovered

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(isHovered ? Palette.neutralSoft : .clear)
            .allowsHitTesting(false)
    }
}

/// Whether the pointer is over one sidebar element.
@MainActor @Observable
final class SidebarPointer {
    private(set) var isInside = false

    func set(_ inside: Bool) {
        _ = update(inside)
    }

    /// Writes only a change, so a repeated report invalidates nothing; true when it changed.
    func update(_ inside: Bool) -> Bool {
        guard inside != isInside else { return false }
        isInside = inside
        return true
    }
}

/// Tracks the pointer over `content`, tells it through `\.sidebarHovered`, and fades the
/// highlight in behind it. The pointer stays an arrow, as macOS sidebars do.
struct SidebarHoverSurface<Content: View>: View {
    let target: SidebarHoverTarget
    let highlight: SidebarHoverHighlight
    @ViewBuilder let content: Content
    @State private var pointer = SidebarPointer()
    @Environment(\.sidebarHoverPreview) private var preview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isHovered = pointer.isInside || preview.contains(target)
        content
            .environment(\.sidebarHovered, isHovered)
            .background(alignment: .leading) { background(isHovered: isHovered) }
            .contentShape(Rectangle())
            .onHover(perform: pointer.set)
            .animation(Motion.hover(reduceMotion: reduceMotion), value: isHovered)
    }

    @ViewBuilder private func background(isHovered: Bool) -> some View {
        if case .row(let isSelected, let isExpanded) = highlight {
            let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            shape
                .fill(SidebarHoverLook.fill(isSelected: isSelected, isHovered: isHovered))
                .overlay(shape.fill(SidebarHoverLook.lift(isSelected: isSelected, isHovered: isHovered)))
                .frame(width: SidebarHoverLook.width(isExpanded: isExpanded))
        }
    }
}

/// The sidebar's buttons: a plain label on the hover surface.
struct SidebarHoverStyle: ButtonStyle {
    let target: SidebarHoverTarget
    let highlight: SidebarHoverHighlight

    func makeBody(configuration: Configuration) -> some View {
        SidebarHoverSurface(target: target, highlight: highlight) { configuration.label }
    }
}

extension View {
    /// Hover feedback for a sidebar element that is not a button.
    func sidebarHover(_ target: SidebarHoverTarget, highlight: SidebarHoverHighlight = .none) -> some View {
        SidebarHoverSurface(target: target, highlight: highlight) { self }
    }
}
