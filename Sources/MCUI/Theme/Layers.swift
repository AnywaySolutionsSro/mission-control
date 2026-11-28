import SwiftUI

/// Flat translucent layers for the session view: low-alpha fills, never Liquid Glass or
/// `Material` (offscreen those render blank or opaque, so snapshots would not match the
/// screen). Over the canvas these read as stacked panes of tinted glass.
public enum Layers {
    /// The session rail.
    public static let rail = Palette.dynamic(light: 0xFFFFFF, lightAlpha: 0.55, dark: 0xFFFFFF, darkAlpha: 0.04)
    /// Panels and assistant bubbles.
    public static let panel = Palette.dynamic(light: 0xFFFFFF, lightAlpha: 0.72, dark: 0xFFFFFF, darkAlpha: 0.05)
    /// The inline approval card: amber, quieter than `Palette.warningSoft`.
    public static let waitingFill = Palette.dynamic(light: 0xE08A00, lightAlpha: 0.08, dark: 0xFFB547, darkAlpha: 0.08)
    /// The accent glow at the top of the backdrop (drawn as a `RadialGradient`, never a blur).
    public static let glow = Palette.accent.opacity(0.10)

    static let shadowColor = Color.black.opacity(0.22)
    static let shadowRadius: CGFloat = 14
    static let shadowY: CGFloat = 6
}

/// A flat translucent layer: a low-alpha fill, a 1 pt hairline, optionally a soft shadow
/// (the Now card and the composer only; never per row). With Reduce Transparency the fill
/// becomes the opaque `Palette.surface`.
struct FlatLayer<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let shape: S
    let fill: Color
    let stroke: Color
    let floating: Bool

    func body(content: Content) -> some View {
        content
            .background(Self.fill(fill, reduceTransparency: reduceTransparency), in: shape)
            // Decoration only: the hairline overlay must never take clicks from what the layer
            // holds (it swallowed every click on the session composer's text view).
            .overlay(shape.strokeBorder(stroke, lineWidth: 1).allowsHitTesting(false))
            .shadow(color: Self.shadow(floating: floating), radius: Layers.shadowRadius, y: Layers.shadowY)
    }

    static func fill(_ fill: Color, reduceTransparency: Bool) -> Color {
        reduceTransparency ? Palette.surface : fill
    }

    static func shadow(floating: Bool) -> Color {
        floating ? Layers.shadowColor : .clear
    }
}

extension View {
    /// Draws this view on a flat layer shaped `shape` (see `FlatLayer`).
    public func flatLayer(
        _ shape: some InsettableShape,
        fill: Color = Layers.panel,
        stroke: Color = Palette.stroke,
        floating: Bool = false
    ) -> some View {
        modifier(FlatLayer(shape: shape, fill: fill, stroke: stroke, floating: floating))
    }
}

/// Bubble outlines: every corner round except a small "tail" corner at the bottom,
/// on the speaker's side (trailing for the user, leading for the assistant).
public enum BubbleShape {
    public static func user() -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: Metrics.panelRadius,
            bottomLeadingRadius: Metrics.panelRadius,
            bottomTrailingRadius: Metrics.bubbleTailRadius,
            topTrailingRadius: Metrics.panelRadius,
            style: .continuous
        )
    }

    public static func assistant() -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: Metrics.panelRadius,
            bottomLeadingRadius: Metrics.bubbleTailRadius,
            bottomTrailingRadius: Metrics.panelRadius,
            topTrailingRadius: Metrics.panelRadius,
            style: .continuous
        )
    }
}
