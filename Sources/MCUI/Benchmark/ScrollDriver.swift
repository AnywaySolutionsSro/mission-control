import AppKit
import CoreGraphics

/// A steady two-finger scroll, as a trackpad moves the content: `speed` points per second
/// for `drag` seconds, then coasting that decays over `coast` seconds, a short `pause`, and
/// the same the other way. Up (earlier content, positive deltas) first.
struct ScrollGesture {
    enum Stage: Equatable {
        case drag, coast, pause
    }

    let speed: Double
    let drag: Double
    let coast: Double
    let pause: Double
    /// The coasting speed's fall per second (the fraction kept).
    let decay: Double
    private(set) var direction = 1.0
    private(set) var stage = Stage.drag
    private var elapsed = 0.0

    init(speed: Double = 1_400, drag: Double = 1.2, coast: Double = 0.45, pause: Double = 0.15, decay: Double = 0.02) {
        self.speed = speed
        self.drag = drag
        self.coast = coast
        self.pause = pause
        self.decay = decay
    }

    /// The pixel delta for the next `dt` seconds, or nil while pausing.
    mutating func next(dt: Double) -> Double? {
        elapsed += dt
        switch stage {
        case .drag:
            if elapsed >= drag { advance(to: .coast) }
            return direction * speed * dt
        case .coast:
            let velocity = speed * pow(decay, elapsed)
            if elapsed >= coast { advance(to: .pause) }
            return direction * velocity * dt
        case .pause:
            guard elapsed >= pause else { return nil }
            advance(to: .drag)
            direction = -direction
            return nil
        }
    }

    private mutating func advance(to next: Stage) {
        stage = next
        elapsed = 0
    }
}

/// Sends real scroll-wheel events (`CGEvent`, continuous, in pixels) to a scroll view, at
/// its centre, and measures how far its content really moved.
///
/// The events carry no gesture phases. With phases, `NSScrollView` hands the gesture to
/// AppKit's concurrent tracking, which waits for the rest of the gesture from the window
/// server's own event stream, where an app cannot put events: it stalls. Without phases
/// each event scrolls the clip view at once, as a precise mouse wheel does, and SwiftUI
/// does the same work for every new position.
@MainActor
final class ScrollDriver {
    let scrollView: NSScrollView
    private(set) var events = 0
    /// The total distance the clip view moved, in points.
    private(set) var distance = 0.0
    /// The part of a delta below one pixel, carried to the next event.
    private var carry = 0.0
    /// Where the content was last seen: AppKit may move it after the event (a gesture
    /// scrolls on the display's clock), so movement is counted between sightings.
    private var seen: CGFloat

    /// Hands an event to the scroll view (`wheel`; tests scroll the clip view themselves:
    /// in a test process AppKit's scroll handling stops the main run loop, which ends it).
    private let deliver: @MainActor (NSScrollView, NSEvent) -> Void

    init(scrollView: NSScrollView, deliver: @escaping @MainActor (NSScrollView, NSEvent) -> Void) {
        self.scrollView = scrollView
        self.deliver = deliver
        seen = scrollView.contentView.bounds.origin.y
    }

    /// The event to the scroll view, as AppKit hands it a wheel event under the pointer.
    static func wheel(_ scrollView: NSScrollView, _ event: NSEvent) {
        scrollView.scrollWheel(with: event)
    }

    /// Counts the movement since the content was last seen.
    func look() {
        let now = scrollView.contentView.bounds.origin.y
        distance += abs(now - seen)
        seen = now
    }

    func send(_ deltaY: Double) {
        let total = deltaY + carry
        let pixels = total.rounded(.towardZero)
        carry = total - pixels
        let event = Self.event(pixels: pixels, at: centre)
        look()
        event.map { deliver(scrollView, $0) }
        events += 1
        look()
    }

    /// The scroll view's centre in global display coordinates (top-left origin, from the
    /// main display's top), as a `CGEvent` places the pointer.
    var centre: CGPoint {
        let rect = BenchmarkWindow.screenRect(of: scrollView)
        return CGPoint(x: rect.midX, y: CGDisplayBounds(CGMainDisplayID()).height - rect.midY)
    }

    static func event(pixels: Double, at location: CGPoint) -> NSEvent? {
        CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(pixels), wheel2: 0, wheel3: 0)
            .flatMap { cg in
                cg.location = location
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(pixels))
                cg.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: pixels)
                return NSEvent(cgEvent: cg)
            }
    }
}
