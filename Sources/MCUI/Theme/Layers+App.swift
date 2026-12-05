import SwiftUI

/// App-wide flat layers beyond the session view's set (see `Layers`).
extension Layers {
    /// The backing of a layer that floats over busy content (the New session sheet, the
    /// sidebar while it overlays the content, toasts). Opaque: without a blur, any
    /// translucency lets the text underneath ghost through.
    public static let sheet = Palette.surface
}
