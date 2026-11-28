import SwiftUI

/// Where a drop on the conversation goes: the same add path as the composer's paperclip,
/// paste and drop (so the same validation, limits and refusals), and nowhere when off.
@MainActor
enum AttachmentDropRouter {
    /// Takes the dropped items (they load in the background); true when some might be
    /// attachments. Nothing is taken without actions, while off, or for an empty drop.
    static func accept(_ providers: [NSItemProvider], actions: AttachmentActions?, isEnabled: Bool) -> Bool {
        guard let actions, isEnabled, !providers.isEmpty else { return false }
        Task { @MainActor in
            let candidates = await AttachmentDrop.candidates(from: providers)
            if !candidates.isEmpty {
                actions.add(candidates)
            }
        }
        return true
    }
}

/// The flat cover shown over the conversation while files are dragged over it.
struct AttachmentDropOverlay: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
        VStack(spacing: Metrics.sm) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 30, weight: .regular))
            Text("Drop to attach")
                .font(Typography.secondary.weight(.semibold))
        }
        .foregroundStyle(Palette.accent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas.opacity(0.92), in: shape)
        .overlay(shape.strokeBorder(Palette.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
        .padding(Metrics.sm)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Drop to attach")
    }
}

/// Makes a whole area a drop target for attachments, with the overlay while dragging.
struct AttachmentDropArea: ViewModifier {
    let actions: AttachmentActions?
    let isEnabled: Bool
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: AttachmentDrop.types, isTargeted: $isTargeted, perform: accept)
            .overlay {
                AttachmentDropOverlay()
                    .opacity(Self.overlayOpacity(isTargeted: isTargeted, isEnabled: isEnabled, hasActions: actions != nil))
            }
    }

    /// The overlay shows only while dragging over an area that would take the drop.
    static func overlayOpacity(isTargeted: Bool, isEnabled: Bool, hasActions: Bool) -> Double {
        isTargeted && isEnabled && hasActions ? 1 : 0
    }

    func accept(_ providers: [NSItemProvider]) -> Bool {
        AttachmentDropRouter.accept(providers, actions: actions, isEnabled: isEnabled)
    }
}

extension View {
    /// Drops of files and images anywhere on this view attach them (off: nothing happens).
    func attachmentDropArea(actions: AttachmentActions?, isEnabled: Bool) -> some View {
        modifier(AttachmentDropArea(actions: actions, isEnabled: isEnabled))
    }
}
