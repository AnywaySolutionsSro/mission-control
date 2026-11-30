import AppKit
import SwiftUI

/// Performance diagnostics' frame clock: a display link on the window's screen notes each
/// frame in the probe (`FrameTally`) and keeps the window's size, backing scale and refresh
/// rate (`DisplayInfo`). Shown only while diagnostics are on; it draws nothing and takes no
/// clicks.
struct FrameMeter: NSViewRepresentable {
    let probe: RenderProbe

    func makeNSView(context: Context) -> FrameMeterView {
        FrameMeterView(probe: probe)
    }

    func updateNSView(_ view: FrameMeterView, context: Context) {
        view.probe = probe
    }

    static func dismantleNSView(_ view: FrameMeterView, coordinator: ()) {
        view.stop()
    }
}

final class FrameMeterView: NSView {
    var probe: RenderProbe
    private(set) var link: CADisplayLink?

    init(probe: RenderProbe) {
        self.probe = probe
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    /// The link runs while the view is in a window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        let link = displayLink(target: self, selector: #selector(frame(_:)))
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

    /// One frame at `timestamp`, against the window's screen's rate.
    func note(timestamp: TimeInterval) {
        let display = DisplayInfo(
            size: window?.frame.size ?? .zero, scale: window?.backingScaleFactor ?? 1,
            framesPerSecond: window?.screen?.maximumFramesPerSecond ?? Self.fallbackRate)
        probe.display = display
        probe.frames.note(timestamp: timestamp, budget: display.frameBudget)
    }

    /// The rate assumed for a window on no screen.
    static let fallbackRate = 60
}
