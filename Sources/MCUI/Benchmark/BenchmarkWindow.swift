import AppKit

/// A screen as the benchmark sees it (`NSScreen`, or a test's own).
struct BenchmarkScreen: Equatable {
    var name: String
    var builtIn: Bool
    var frame: NSRect
    var visibleFrame: NSRect
    var refreshHz: Int

    init(name: String, builtIn: Bool, frame: NSRect, visibleFrame: NSRect, refreshHz: Int) {
        self.name = name
        self.builtIn = builtIn
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.refreshHz = refreshHz
    }

    init(_ screen: NSScreen) {
        self.init(
            name: screen.localizedName, builtIn: Self.isBuiltIn(screen.deviceDescription), frame: screen.frame,
            visibleFrame: screen.visibleFrame, refreshHz: screen.maximumFramesPerSecond)
    }

    /// The Mac's own display (a laptop's), by its display id.
    static func isBuiltIn(_ description: [NSDeviceDescriptionKey: Any]) -> Bool {
        guard let number = description[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(number.uint32Value) != 0
    }
}

/// The benchmark's hold on the main window: which screen it goes to, the conversation's
/// scroll view in it, the steps of a resize, and putting its frame back afterwards. It
/// moves and sizes only Octopod's own window.
@MainActor
final class BenchmarkWindow {
    let window: NSWindow
    private let originalFrame: NSRect

    init(window: NSWindow) {
        self.window = window
        originalFrame = window.frame
    }

    /// The app's main window: the first visible window that can be main (not the menu bar
    /// panel or a sheet).
    static func main(among windows: [NSWindow]) -> NSWindow? {
        windows.first { $0.isVisible && $0.canBecomeMain }
    }

    /// The screen a run asks for: the built-in one, the first other one, or where the window is.
    static func pick(_ choice: BenchmarkOptions.Screen, builtIn: [Bool], current: Int?) -> Int? {
        switch choice {
        case .current: current ?? builtIn.indices.first
        case .builtin: builtIn.firstIndex(of: true)
        case .external: builtIn.firstIndex(of: false)
        }
    }

    /// Moves the window to the asked screen, centred in its visible frame at its own size
    /// (shrunk to fit). nil when there is no such screen.
    func move(to choice: BenchmarkOptions.Screen, screens: [BenchmarkScreen]) -> BenchmarkScreen? {
        let centre = NSPoint(x: window.frame.midX, y: window.frame.midY)
        let current = screens.firstIndex { $0.frame.contains(centre) }
        guard let index = Self.pick(choice, builtIn: screens.map(\.builtIn), current: current) else { return nil }
        let visible = screens[index].visibleFrame
        let size = CGSize(width: min(window.frame.width, visible.width), height: min(window.frame.height, visible.height))
        let origin = CGPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
        window.setFrame(NSRect(origin: origin, size: size), display: true)
        return screens[index]
    }

    /// The conversation's scroll view: the largest scroll view in the window whose content
    /// is taller than it shows.
    func conversation() -> NSScrollView? {
        guard let root = window.contentView else { return nil }
        return Self.scrollViews(in: root)
            .filter { $0.contentView.documentRect.height > $0.contentView.bounds.height }
            .max { Self.area($0) < Self.area($1) }
    }

    static func area(_ view: NSView) -> CGFloat {
        view.bounds.width * view.bounds.height
    }

    static func scrollViews(in view: NSView) -> [NSScrollView] {
        let own = (view as? NSScrollView).map { [$0] } ?? []
        return own + view.subviews.flatMap(scrollViews(in:))
    }

    /// Moves the window (within `screen`) so that `pointer` (screen coordinates, as
    /// `NSEvent.mouseLocation`) rests on the scroll view's centre, as a hand on a trackpad
    /// leaves it; true when the pointer is then over it.
    func bringUnder(pointer: NSPoint, scrollView: NSScrollView, screen: BenchmarkScreen) -> Bool {
        guard screen.frame.contains(pointer) else { return false }
        let rect = Self.screenRect(of: scrollView)
        var frame = window.frame.offsetBy(dx: pointer.x - rect.midX, dy: pointer.y - rect.midY)
        let visible = screen.visibleFrame
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        window.setFrame(frame, display: true)
        return Self.screenRect(of: scrollView).contains(pointer)
    }

    /// The view's rectangle in screen coordinates.
    static func screenRect(of view: NSView) -> NSRect {
        let inWindow = view.convert(view.bounds, to: nil)
        return view.window?.convertToScreen(inWindow) ?? inWindow
    }

    /// The window `delta` points narrower (or wider), never below its minimum, its
    /// top-left corner kept.
    func resize(widthBy delta: CGFloat) {
        var frame = window.frame
        let smallest = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).width
        frame.size.width = max(frame.width + delta, smallest)
        window.setFrame(frame, display: true)
    }

    /// Back where and as large as it was when the run found it.
    func restore() {
        window.setFrame(originalFrame, display: true)
    }
}
