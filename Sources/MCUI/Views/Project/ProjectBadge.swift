import SwiftUI

/// A project's mark, the same wherever the project appears: its logo, or until it has one a
/// monogram on a quiet neutral tint that is always the same for the same project.
struct ProjectBadge: View {
    let logos: ProjectLogos
    /// What the tint and the logo are looked up by; empty for a project that is not known.
    let projectPath: String
    /// The display name, already sanitized.
    let name: String
    let size: CGFloat

    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.projectBadge)
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        Group {
            if let image = logos.image(for: projectPath) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Text(verbatim: Self.initials(of: name))
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.tint(for: projectPath.isEmpty ? name : projectPath))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        .accessibilityHidden(true)
    }

    /// Up to two letters: the first of the name's first two words (`mission-control` → `MC`),
    /// or the first of a single word; a dot for a name with no letters or digits.
    static func initials(of name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        let letters = words.prefix(2).compactMap(\.first)
        return letters.isEmpty ? "·" : String(letters).uppercased()
    }

    static func tint(for key: String) -> Color {
        Palette.monogramTints[tintIndex(for: key)]
    }

    /// Stable across launches and machines (FNV-1a), unlike `Hasher`.
    static func tintIndex(for key: String) -> Int {
        let hash = key.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return Int(hash % UInt32(Palette.monogramTints.count))
    }
}

extension Palette {
    /// The monograms' fills: greys leaning slightly cool, warm, green, mauve, slate and sand.
    /// Quiet on purpose: they tell projects apart without competing with the accent or with
    /// the colours that mean something.
    static let monogramTints: [Color] = [
        dynamic(light: 0xE2E4E9, dark: 0x2A2C32),
        dynamic(light: 0xE9E5E0, dark: 0x312E2A),
        dynamic(light: 0xE1E8E3, dark: 0x29302C),
        dynamic(light: 0xE8E3E9, dark: 0x302B32),
        dynamic(light: 0xDFE6EB, dark: 0x272E34),
        dynamic(light: 0xEBE8DE, dark: 0x33312A),
    ]
}
