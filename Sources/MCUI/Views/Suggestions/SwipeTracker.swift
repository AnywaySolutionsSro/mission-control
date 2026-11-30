import AppKit
import SwiftUI

/// Which ways a row can be swiped now: right while its button shows and works, left while
/// its menu's Dismiss works.
struct SwipeOffers: Equatable {
    var open: Bool
    var dismiss: Bool
}

/// One row's swipe as SwiftUI draws it: `RowSwipe` fed by the row's scroll events, the
/// offset and armed side it shows, the haptic at the threshold, and the spring back.
@MainActor
@Observable
final class SwipeTracker {
    /// Where the row is drawn, right positive.
    private(set) var offset: CGFloat = 0
    /// The side a lift would commit now.
    private(set) var armed: SwipeAction?
    @ObservationIgnored private var machine = RowSwipe(width: 0, allowsOpen: false, allowsDismiss: false)
    /// Plays the threshold's haptic (tests count it instead).
    @ObservationIgnored var haptic: @MainActor () -> Void = SwipeTracker.playHaptic

    var threshold: CGFloat { machine.threshold }

    /// How near the commit point the row is, from 0 to 1.
    var progress: CGFloat { min(abs(offset) / threshold, 1) }

    /// One scroll event over a row `width` wide offering `offers`: true when it was the row's.
    /// A committed swipe calls `commit` once, after the row has started back to rest.
    func receive(
        _ event: SwipeEvent, width: CGFloat, offers: SwipeOffers, reduceMotion: Bool, commit: (SwipeAction) -> Void
    ) -> Bool {
        machine.update(width: width, allowsOpen: offers.open, allowsDismiss: offers.dismiss)
        let output = machine.handle(event)
        if output.haptic { haptic() }
        armed = machine.armed
        if output.settled {
            withAnimation(Self.settleAnimation(reduceMotion: reduceMotion)) { offset = 0 }
        } else if output.consumed {
            offset = machine.offset
        }
        if let action = output.commit { commit(action) }
        return output.consumed
    }

    /// The spring back to rest: none under Reduce Motion, where the row simply returns.
    static func settleAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : Motion.card
    }

    /// The trackpad's tap as the swipe crosses its threshold (nothing on a Mac without one).
    static func playHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

/// What shows in the gap a swiped row leaves: its button's title on the leading side, Dismiss
/// on the trailing side, soft until the swipe passes its threshold and solid after. While the
/// gap is too narrow for the title, only the icon shows.
struct SwipeHint: View {
    let action: SwipeAction
    let title: String
    let width: CGFloat
    let isArmed: Bool

    var body: some View {
        let tint = Self.tint(action)
        let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
        // The label shows once there is room for all of it; before that, the icon alone.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Metrics.xs) {
                icon
                Text(verbatim: title)
                    .font(Typography.small.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize()
            icon
        }
        .foregroundStyle(isArmed ? Palette.primaryText : tint)
        .padding(.horizontal, Metrics.md)
        .frame(width: width, alignment: action == .open ? .leading : .trailing)
        .frame(maxHeight: .infinity)
        .background(isArmed ? tint : tint.opacity(0.14), in: shape)
        .clipShape(shape)
        .accessibilityHidden(true)
    }

    private var icon: some View {
        Image(systemName: Self.symbol(action))
            .font(.system(size: 12, weight: .semibold))
            .fixedSize()
    }

    static func tint(_ action: SwipeAction) -> Color {
        action == .open ? Palette.accent : Palette.danger
    }

    static func symbol(_ action: SwipeAction) -> String {
        action == .open ? "arrow.right.circle.fill" : "xmark.circle.fill"
    }
}
