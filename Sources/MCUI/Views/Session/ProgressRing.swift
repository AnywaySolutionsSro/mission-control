import SwiftUI

/// A plan's progress as a ring: an accent arc on a quiet track, `done / total`, with the
/// count in the middle. Under Reduce Motion the arc snaps to its new length.
struct ProgressRing: View {
    let done: Int
    let total: Int
    let diameter: CGFloat
    var lineWidth: CGFloat = 4
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fraction = Self.fraction(done: done, total: total)
        ZStack {
            Circle()
                .stroke(Palette.neutralSoft, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(Palette.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(verbatim: Self.centerText(done: done, total: total))
                .font(Typography.railBadge)
                .foregroundStyle(Palette.textSecondary)
        }
        .padding(lineWidth / 2)
        .frame(width: diameter, height: diameter)
        .animation(Self.animation(reduceMotion: reduceMotion), value: fraction)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: "Progress"))
        .accessibilityValue(Text(verbatim: Self.valueText(done: done, total: total)))
    }

    /// `done / total`, clamped to 0…1; 0 for an empty plan.
    static func fraction(done: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(done) / Double(total)))
    }

    /// "2/4" inside the ring.
    static func centerText(done: Int, total: Int) -> String {
        "\(clampedDone(done, total))/\(max(0, total))"
    }

    /// The VoiceOver value: "2 of 4 steps", "1 of 1 step".
    static func valueText(done: Int, total: Int) -> String {
        let total = max(0, total)
        return "\(clampedDone(done, total)) of \(total) \(total == 1 ? "step" : "steps")"
    }

    /// The arc's animation: none under Reduce Motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : Motion.card
    }

    private static func clampedDone(_ done: Int, _ total: Int) -> Int {
        min(max(0, done), max(0, total))
    }
}
