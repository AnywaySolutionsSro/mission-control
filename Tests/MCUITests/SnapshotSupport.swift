import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum SnapshotSize {
    static let window = CGSize(width: 1280, height: 800)
    static let card = CGSize(width: 860, height: 300)
    static let menuBar = CGSize(width: 340, height: 380)
    static let gallery = CGSize(width: 560, height: 220)
}

extension TerminalLauncher {
    /// Starts nothing, so snapshot tests never spawn ssh or tmux.
    static let inert = TerminalLauncher { _, _ in }
}

/// Where the reference images may be compared pixel for pixel.
///
/// Text and blur rasterise differently between macOS releases and between
/// machines, so the references only match on the macOS version they were
/// recorded on (`__Snapshots__/RECORDED_ON`, "major.minor"). Elsewhere, for
/// example on the CI runner, every view is still rendered (so it can't crash
/// and stays measured) and written to `MC_SNAPSHOT_OUT` when that is set, but
/// not compared. `MC_SNAPSHOT_RENDER_ONLY=1` forces that mode locally.
enum SnapshotPolicy {
    static let recordedOnFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("__Snapshots__/RECORDED_ON")

    static func currentOS() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)"
    }

    static func recordedOn() -> String? {
        (try? String(contentsOf: recordedOnFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func shouldCompare(
        recorded: String? = recordedOn(),
        current: String = currentOS(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard environment["MC_SNAPSHOT_RENDER_ONLY"] != "1" else { return false }
        return recorded == current
    }

    static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["MC_SNAPSHOT_OUT"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

/// Renders `controller` offscreen at `size`, the same way the comparison does.
@MainActor
func renderPNG(_ controller: NSViewController, size: CGSize) -> Data? {
    let view = controller.view
    view.frame = CGRect(origin: .zero, size: size)
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep.representation(using: .png, properties: [:])
}

/// Runs `body` with SwiftUI, AppKit and Core Animation animations off, so a control that
/// animates into its state (a switch knob sliding on, a fade, an expanding sidebar) is drawn
/// where it ends and never captured mid-flight, however busy the machine is.
@MainActor
func withoutAnimations<Result>(_ body: () -> Result) -> Result {
    NSAnimationContext.beginGrouping()
    NSAnimationContext.current.duration = 0
    NSAnimationContext.current.allowsImplicitAnimation = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer {
        CATransaction.commit()
        NSAnimationContext.endGrouping()
    }
    return body()
}

/// Runs `body` inside its own autorelease pool.
///
/// An AppKit text field (a `TextField`'s value or placeholder) can draw its text a pixel or
/// two off its baseline when other views were drawn on the main thread earlier in the same
/// autorelease pool. The main run loop drains its pool once per turn, and in a whole-target
/// run one turn holds many tests' main-actor work, so that earlier drawing is often another
/// test's. Every later render in the pool drew the text in the same wrong place (ten in a
/// row; `CATransaction.flush()` between them changed nothing), while the first render in a
/// fresh pool drew it right, every time. So each snapshot render starts its own pool.
@MainActor
func inFreshPool<Result>(_ body: () -> Result) -> Result {
    autoreleasepool { body() }
}

/// Renders `view` in dark and light appearance and compares it with the
/// reference images in `__Snapshots__/` (see `SnapshotPolicy`). Every render is settled:
/// animations are off (`withoutAnimations`), and it runs in a fresh autorelease pool
/// (`inFreshPool`).
@MainActor
func assertAppearances(
    of view: some View,
    size: CGSize,
    named name: String,
    appearances: [NSAppearance.Name] = [.darkAqua, .aqua],
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    testName: String = #function,
    line: UInt = #line,
    column: UInt = #column
) {
    // A real window on screen changes how AppKit aligns text in offscreen views: a text
    // field's placeholder moves by a pixel. Such a window is put away for the render and
    // brought back as it was. Test windows are left alone (`RealWindows.putAway`).
    let restoreWindows = RealWindows.putAway()
    defer { restoreWindows() }
    let compare = SnapshotPolicy.shouldCompare()
    // The views drawn stay alive until the caller's pool drains, as before the fresh pools:
    // a view that leaves runs its `onDisappear` (the memory list then closes its subscription
    // and forgets its notes), and the next render of the same model would draw that instead.
    var drawn: [NSViewController] = []
    defer { drawn.forEach { _ = Unmanaged.passRetained($0).autorelease() } }
    for appearance in appearances {
        let root = view
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview)
            .environment(\.terminalSystem, .fake())
            .frame(width: size.width, height: size.height)
            .transaction { transaction in
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        func makeController() -> NSViewController {
            let controller = NSHostingController(rootView: root)
            controller.view.appearance = NSAppearance(named: appearance)
            drawn.append(controller)
            return controller
        }
        let suffix = appearance == .darkAqua ? "dark" : "light"
        guard compare else {
            let png = inFreshPool { withoutAnimations { renderPNG(makeController(), size: size) } }
            #expect(png != nil, "\(name)-\(suffix) did not render")
            if let png, let directory = SnapshotPolicy.outputDirectory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let base = String(testName.prefix { $0 != "(" })
                try? png.write(to: directory.appendingPathComponent("\(base).\(name)-\(suffix).png"))
            }
            continue
        }
        // Built, laid out, drawn and compared in a fresh autorelease pool, so what an earlier
        // test drew on the main thread in the same run-loop turn cannot move a text field's
        // text (`inFreshPool`). A mismatch is reported the first time.
        let problem = inFreshPool {
            withoutAnimations {
                verifySnapshot(
                    of: makeController(), as: .image(perceptualPrecision: 0.98, size: size),
                    named: name + "-" + suffix, file: filePath, testName: testName, line: line)
            }
        }
        if let problem {
            Issue.record(
                Comment(rawValue: problem),
                sourceLocation: SourceLocation(
                    fileID: String(describing: fileID), filePath: String(describing: filePath), line: Int(line),
                    column: Int(column)))
        }
    }
}

/// The app's visible windows, hidden while a snapshot renders.
///
/// Test windows (`TestWindow`) are not touched. They never show on a screen, and one may belong
/// to a window test suspended between its steps: ordering it out and back would take its key
/// status away and give it back, and SwiftUI then moves its keyboard. A snapshot cannot take the
/// window turn instead (`WindowTurn`): it renders synchronously on the main actor, and waiting
/// there for the turn would stop the very window test that has to finish to give it back.
@MainActor
enum RealWindows {
    /// Orders every visible window that is not a test window out and returns what puts them
    /// back, key window last.
    static func putAway() -> @MainActor () -> Void {
        let visible = NSApplication.shared.windows.filter { $0.isVisible && !($0 is TestWindow) }
        let key = visible.first(where: \.isKeyWindow)
        visible.forEach { $0.orderOut(nil) }
        return {
            for window in visible where window !== key { window.orderFront(nil) }
            key?.makeKeyAndOrderFront(nil)
        }
    }
}

/// A canvas-coloured backdrop for component snapshots.
struct Canvas<Content: View>: View {
    var alignment: Alignment = .center
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .background(Palette.canvas)
    }
}

@MainActor
enum Models {
    static func typical(connection: ConnectionState = .connected) -> AppModel {
        // Cards measure their text where they are drawn, so a snapshot never shows "Checking…".
        _ = CardLayoutStore.measureForTests()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        for (n, record) in Fixtures.decided.enumerated() {
            model.apply(.event(seq: Int64(2 + n), .decisionResolved(record)))
        }
        model.apply(.projects(Fixtures.projects))
        return model
    }

    static func empty() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [], pending: [])))
        return model
    }

    static func hostile() -> AppModel {
        let model = typical()
        model.apply(.event(seq: 20, .snapshot(sessions: Fixtures.sessions, pending: [Fixtures.decisions[0], Fixtures.hostile])))
        model.select(decision: Fixtures.hostile.id)
        return model
    }
}
