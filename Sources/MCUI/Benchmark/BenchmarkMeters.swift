import AppKit
import QuartzCore

/// The benchmark's frame clock: a display link on the window's screen, at that screen's own
/// rate, handing each frame's timestamp and budget to `onFrame`.
@MainActor
final class BenchmarkFrameClock: NSObject {
    private(set) var link: CADisplayLink?
    private let onFrame: (TimeInterval, TimeInterval) -> Void
    private weak var window: NSWindow?

    init(onFrame: @escaping (TimeInterval, TimeInterval) -> Void) {
        self.onFrame = onFrame
    }

    var isRunning: Bool { link != nil }

    /// Starts on `window`'s content view (it follows the window to its screen).
    func start(on window: NSWindow) {
        stop()
        guard let view = window.contentView else { return }
        self.window = window
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc func frame(_ link: CADisplayLink) {
        note(timestamp: link.timestamp)
    }

    func note(timestamp: TimeInterval) {
        let rate = window?.screen?.maximumFramesPerSecond ?? FrameMeterView.fallbackRate
        onFrame(timestamp, 1 / Double(max(rate, 1)))
    }
}

/// The main thread's awake time: a run-loop observer adds each stretch from waking to
/// waiting again.
@MainActor
final class MainThreadBusyMeter {
    private var observer: CFRunLoopObserver?
    private var wokeAt: Double?
    private let now: () -> Double
    private let onBusy: (Double) -> Void

    init(now: @escaping () -> Double = MonotonicClock.seconds, onBusy: @escaping (Double) -> Void) {
        self.now = now
        self.onBusy = onBusy
    }

    var isRunning: Bool { observer != nil }

    func start() {
        stop()
        wokeAt = now()
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated { self?.note(activity) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    func stop() {
        if let observer {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        }
        observer = nil
    }

    /// Woke: the stretch starts. About to wait: it ends and counts.
    func note(_ activity: CFRunLoopActivity) {
        let time = now()
        if activity == .afterWaiting {
            wokeAt = time
        } else if let start = wokeAt {
            onBusy(time - start)
            wokeAt = nil
        }
    }
}
