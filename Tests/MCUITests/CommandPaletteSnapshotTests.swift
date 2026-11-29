import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// The palette, the argument sheet and command answers, dark and light.
@MainActor
struct CommandPaletteSnapshotTests {
    static let size = CGSize(width: 720, height: 520)
    static let outputSize = CGSize(width: 720, height: 300)

    var model: AppModel { AppModel(now: Fixtures.now, clock: { Fixtures.now }) }

    func palette(query: String, selection: Int = 0) -> some View {
        let rows = CommandPalette.rows(catalog: CommandPaletteTests.claude, agent: .claude, query: query)
        let state = PaletteState(sessionId: CommandPaletteTests.id, query: query, rows: rows, selection: selection, returnsToComposer: false)
        return Canvas(alignment: .top) { CommandPaletteView(state: state, actions: PaletteActions(model: model)) }
    }

    @Test func paletteWithSections() {
        assertAppearances(of: palette(query: "", selection: 2), size: Self.size, named: "palette-sections")
    }

    @Test func paletteFiltered() {
        assertAppearances(of: palette(query: "co"), size: Self.size, named: "palette-filtered")
        assertAppearances(of: palette(query: "zzz"), size: CGSize(width: 720, height: 200), named: "palette-empty")
    }

    @Test func argumentSheet() {
        let request = CommandArgumentRequest(
            sessionId: CommandPaletteTests.id, name: .review, text: "-main", review: .baseBranch,
            error: AppModel.argumentError(.review, review: .baseBranch), returnsToComposer: false)
        let view = Canvas(alignment: .top) { CommandArgumentSheet(request: request, actions: ArgumentActions(model: model)) }
        assertAppearances(of: view, size: CGSize(width: 720, height: 300), named: "command-argument-review")
    }

    func output(_ name: SessionCommand.Name, _ output: CommandOutput, canConfirm: Bool = false) -> some View {
        Canvas(alignment: .top) {
            CommandOutputView(
                output: ShownCommandOutput(command: name, output: output), canConfirmRewind: canConfirm,
                actions: OutputActions(model: model, sessionId: CommandPaletteTests.id))
        }
    }

    @Test func outputs() {
        let table = CommandOutput.table(
            title: "Context window", rows: [["System prompt", "3.1k"], ["Tools", "11.4k"], ["Messages", "42.0k"]])
        assertAppearances(of: output(.context, table), size: Self.outputSize, named: "command-output-table")
        let servers = CommandOutput.mcp([
            McpServerInfo(name: "github", state: .connected, toolCount: 26),
            McpServerInfo(name: "linear", state: .needsAuth, toolCount: nil),
        ])
        assertAppearances(of: output(.mcpList, servers), size: Self.outputSize, named: "command-output-mcp")
        let preview = CommandOutput.rewindPreview(files: ["Sources/App/Login.swift", "Tests/LoginTests.swift"], added: 12, removed: 40)
        assertAppearances(of: output(.rewindFiles, preview, canConfirm: true), size: Self.outputSize, named: "command-output-rewind")
        assertAppearances(
            of: output(.mcpLogin, .openURL("https://example.com/oauth/authorize?client=octopod")), size: Self.outputSize,
            named: "command-output-link")
        assertAppearances(
            of: output(.status, .text("Model: Opus\nMode: Ask before risky actions\nFolder: mission-control")),
            size: Self.outputSize, named: "command-output-text")
    }
}
