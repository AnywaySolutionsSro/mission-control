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

/// Renders `view` in dark and light appearance and compares it with the
/// reference images in `__Snapshots__/` (see `SnapshotPolicy`). Every render is settled:
/// animations are off (`withoutAnimations`).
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
    // A real window on screen (the composer's hit tests open one, and suspend while it is
    // up) changes how AppKit aligns text in offscreen views: a text field's placeholder
    // moves by a pixel. It is put away for the render and brought back as it was.
    let restoreWindows = RealWindows.putAway()
    defer { restoreWindows() }
    let compare = SnapshotPolicy.shouldCompare()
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
            return controller
        }
        let controller = makeController()
        let suffix = appearance == .darkAqua ? "dark" : "light"
        guard compare else {
            let png = withoutAnimations { renderPNG(controller, size: size) }
            #expect(png != nil, "\(name)-\(suffix) did not render")
            if let png, let directory = SnapshotPolicy.outputDirectory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let base = String(testName.prefix { $0 != "(" })
                try? png.write(to: directory.appendingPathComponent("\(base).\(name)-\(suffix).png"))
            }
            continue
        }
        // Beside other tests' windows a render can still come out a pixel off (a text field's
        // placeholder); a mismatch is taken again, twice at most, before it counts. Anything
        // else (a missing reference, which is recorded) is reported the first time.
        func failure(of controller: NSViewController) -> String? {
            withoutAnimations {
                verifySnapshot(
                    of: controller, as: .image(perceptualPrecision: 0.98, size: size), named: name + "-" + suffix,
                    file: filePath, testName: testName, line: line)
            }
        }
        var problem = failure(of: controller)
        var retakes = 2
        while let message = problem, message.contains("does not match reference"), retakes > 0 {
            retakes -= 1
            problem = failure(of: makeController())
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
@MainActor
enum RealWindows {
    /// Orders every visible window out and returns what puts them back, key window last.
    static func putAway() -> @MainActor () -> Void {
        let visible = NSApplication.shared.windows.filter(\.isVisible)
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
        CardLayoutStore.shared.measuresInline = true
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
