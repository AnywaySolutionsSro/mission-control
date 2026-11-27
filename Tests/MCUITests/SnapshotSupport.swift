import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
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

/// Renders `view` in dark and light appearance and compares it with the
/// reference images in `__Snapshots__/`.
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
