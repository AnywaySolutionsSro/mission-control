import AppKit
import SwiftUI

/// The session view's small interactions as plain values: pressed scale, hover hairlines,
/// the composer's focus ring and the new-row transition. Each respects Reduce Motion.
enum Interaction {
    /// A pressed pill, capsule or icon button sinks a touch.
    static func pressedScale(_ pressed: Bool) -> CGFloat {
        pressed ? 0.97 : 1
    }

    /// A capsule's hairline under the pointer: its own ink, a little stronger.
    static func hoverStroke(rest: Color, ink: Color, isHovered: Bool) -> Color {
        isHovered ? ink.opacity(0.4) : rest
    }

    /// The accent ring while a field has the keyboard (the composer, the search field).
    static func focusRing(isFocused: Bool, rest: Color) -> Color {
        isFocused ? Palette.accent.opacity(0.7) : rest
    }

    /// The icon button's fill: soft while on or hovered.
    static func iconFill(isOn: Bool, isHovered: Bool) -> Color {
        isOn || isHovered ? Palette.neutralSoft : .clear
    }

    /// The icon button's ink: the accent while on.
    static func iconInk(isOn: Bool, isHovered: Bool) -> Color {
        if isOn { return Palette.accent }
        return isHovered ? Palette.textPrimary : Palette.textSecondary
    }

    /// New rows rise and fade in (`Motion.Token.bubbleArrive`), when the list animates
    /// their arrival (`TailFollowLogic.rowAnimation`); under Reduce Motion they simply appear.
    @MainActor static func rowTransition(reduceMotion: Bool) -> AnyTransition {
        Motion.transition(.bubbleArrive, reduceMotion: reduceMotion)
    }
}

extension EnvironmentValues {
    /// Hover affordances shown regardless of the pointer (previews and snapshots).
    @Entry var hoverPreview = false
}

/// Tracks the pointer over its content and fades `isHovered` in (none under Reduce Motion).
///
/// The pointer is this view's own `@State` (FEEL4): conversation rows pass under a still
/// pointer while scrolling, and each row's hover changes only that row. It never goes
/// through an observed object (`SidebarPointer` is the sidebar's), whose write would start a
/// transaction for the whole window.
struct HoverReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var isInside = false
    @Environment(\.hoverPreview) private var preview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.hoverReader)
        let isHovered = isInside || preview
        content(isHovered)
            .onHover(perform: HoverWrite(isInside: $isInside, probe: probe).apply)
            .animation(Motion.hover(reduceMotion: reduceMotion), value: isHovered)
    }
}

/// The pointer came or went over a `HoverReader`: written to its own state only when that
/// changes what is shown, and counted (performance diagnostics).
@MainActor
struct HoverWrite {
    let isInside: Binding<Bool>
    let probe: RenderProbe?

    func apply(_ inside: Bool) {
        guard inside != isInside.wrappedValue else { return }
        isInside.wrappedValue = inside
        probe?.noteWrite(.hover)
    }
}

/// A round, quiet icon button (the header's list toggle): soft on hover, accent while on.
struct IconButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .foregroundStyle(Interaction.iconInk(isOn: isOn, isHovered: isHovered))
                .background(Interaction.iconFill(isOn: isOn, isHovered: isHovered), in: Circle())
                .contentShape(Circle())
                .scaleEffect(Interaction.pressedScale(configuration.isPressed))
        }
    }
}

/// A tool capsule's press and hover: its hairline strengthens under the pointer and it
/// sinks a touch when pressed.
struct ToolCapsuleStyle: ButtonStyle {
    let tone: ToolTone

    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .flatLayer(
                    Capsule(),
                    fill: tone.fill,
                    stroke: Interaction.hoverStroke(rest: tone.stroke, ink: tone.ink, isHovered: isHovered)
                )
                .contentShape(Capsule())
                .scaleEffect(Interaction.pressedScale(configuration.isPressed))
        }
    }
}

/// Copies a message's text; shown on a bubble's corner while the pointer is over it.
struct CopyButton: View {
    let text: String
    /// When the message was sent ("5 Dec 2026 at 11:21"): its tooltip, here on the button
    /// rather than over the whole message, so it never floats over the message's content.
    var sentAt: String?
    var pasteboard: NSPasteboard = .general

    var body: some View {
        Button(action: copy) {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(IconButtonStyle(isOn: false))
        .background(Palette.surface, in: Circle())
        .overlay(Circle().strokeBorder(Palette.stroke, lineWidth: 1))
        .help(Self.help(sentAt: sentAt))
        .accessibilityLabel(Text(verbatim: "Copy message"))
    }

    func copy() {
        Self.copy(text, to: pasteboard)
    }

    /// "Copy · sent 5 Dec 2026 at 11:21", or "Copy".
    static func help(sentAt: String?) -> String {
        sentAt.map { "Copy · sent " + $0 } ?? "Copy"
    }

    static func copy(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// A bubble with the copy button on its top corner (the speaker's side) while hovered.
struct CopyOnHover: ViewModifier {
    let text: String
    let alignment: Alignment
    /// When the message was sent, for the button's tooltip.
    var sentAt: String?

    func body(content: Content) -> some View {
        HoverReader { isHovered in
            content.overlay(alignment: alignment) {
                CopyButton(text: text, sentAt: sentAt)
                    .offset(x: alignment == .topLeading ? -Metrics.sm : Metrics.sm, y: -Metrics.sm)
                    .opacity(isHovered ? 1 : 0)
                    .allowsHitTesting(isHovered)
            }
        }
    }
}
