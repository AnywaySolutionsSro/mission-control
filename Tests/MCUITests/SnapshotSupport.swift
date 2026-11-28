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

/// Renders `view` in dark and light appearance and compares it with the
/// reference images in `__Snapshots__/` (see `SnapshotPolicy`).
///
/// Liquid Glass renders blank offscreen, so glass surfaces use the material
/// fallback unless `glass` is `.liquid`.
@MainActor
func assertAppearances(
    of view: some View,
    size: CGSize,
    named name: String,
    glass: GlassRendering = .material,
    appearances: [NSAppearance.Name] = [.darkAqua, .aqua],
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    testName: String = #function,
    line: UInt = #line,
    column: UInt = #column
) {
    let compare = SnapshotPolicy.shouldCompare()
    for appearance in appearances {
        let root = view
            .environment(\.glassRendering, glass)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview)
            .environment(\.terminalSystem, .fake())
            .frame(width: size.width, height: size.height)
        let controller = NSHostingController(rootView: root)
        controller.view.appearance = NSAppearance(named: appearance)
        let suffix = appearance == .darkAqua ? "dark" : "light"
        guard compare else {
            let png = renderPNG(controller, size: size)
            #expect(png != nil, "\(name)-\(suffix) did not render")
            if let png, let directory = SnapshotPolicy.outputDirectory {
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let base = String(testName.prefix { $0 != "(" })
                try? png.write(to: directory.appendingPathComponent("\(base).\(name)-\(suffix).png"))
            }
            continue
        }
        assertSnapshot(
            of: controller,
            as: .image(perceptualPrecision: 0.98, size: size),
            named: name + "-" + suffix,
            fileID: fileID,
            file: filePath,
            testName: testName,
            line: line,
            column: column
        )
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
