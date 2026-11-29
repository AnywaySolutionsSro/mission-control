import AppKit
import MCProtocol
import SwiftUI

/// A command's answer above the composer (`ShownCommandOutput`): text, a table, the MCP
/// servers, a rewind preview with its confirm button, or a link. A link is plain text with
/// Copy (⌘⇧C) and Open (⌘⇧O); it is never opened by itself, and Open is offered only for
/// `http(s)`. Escape closes the card (`AppModel.cancel`), as does ×.
struct CommandOutputView: View {
    let output: ShownCommandOutput
    var canConfirmRewind = false
    let actions: OutputActions
    var opener: any URLOpening = NSWorkspace.shared
    var pasteboard: NSPasteboard = .general

    static let maxHeight: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack {
                Text(verbatim: output.title).font(Typography.bodyEmphasis)
                Spacer()
                Button(action: actions.dismiss) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.textTertiary)
                .accessibilityLabel("Close")
                .help("Close (Escape)")
            }
            content
        }
        .padding(Metrics.md)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), fill: Palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(output.title)
    }

    @ViewBuilder private var content: some View {
        switch output.content {
        case .done(let text):
            Text(verbatim: text).font(Typography.secondary).foregroundStyle(Palette.textSecondary)
        case .text(let text):
            Scrolling {
                Text(verbatim: text).font(Typography.mono).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .table(let title, let rows, let hidden):
            OutputTable(title: title, rows: rows, hidden: hidden)
        case .mcp(let servers):
            OutputTable(title: "", rows: servers.map(Self.cells), hidden: 0)
        case .rewindPreview(let files, let hidden, let added, let removed):
            rewind(files: files, hidden: hidden, added: added, removed: removed)
        case .link(let text, let url):
            link(text: text, url: url)
        }
    }

    static func cells(_ server: ShownCommandOutput.McpRow) -> [String] {
        [server.name, server.state, server.tools.map { "\($0) tools" } ?? ""]
    }

    private func rewind(files: [String], hidden: Int, added: Int, removed: Int) -> some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Text(verbatim: Self.rewindSummary(files: files.count + hidden, added: added, removed: removed))
                .font(Typography.secondary)
            OutputTable(title: "", rows: files.map { [$0] }, hidden: hidden)
            if canConfirmRewind {
                HStack {
                    Spacer()
                    Button("Rewind files", action: actions.confirmRewind).buttonStyle(PillStyle(kind: .deny))
                }
            }
        }
    }

    static func rewindSummary(files: Int, added: Int, removed: Int) -> String {
        "\(files) \(files == 1 ? "file" : "files") go back: +\(added) −\(removed) lines."
    }

    private func link(text: String, url: URL?) -> some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: text).font(Typography.mono).lineLimit(2).textSelection(.enabled)
            Spacer(minLength: Metrics.sm)
            Button("Copy", action: copy).buttonStyle(PillStyle(kind: .outline))
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("Copy the link (⌘⇧C)")
            if url != nil {
                Button("Open", action: open).buttonStyle(PillStyle(kind: .outline))
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .help("Open in the browser (⌘⇧O)")
            }
        }
    }

    /// Copies the link as shown.
    func copy() {
        guard case .link(let text, _) = output.content else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Opens the link, only when it is one the output allows (`http(s)`).
    func open() {
        guard case .link(_, let url?) = output.content else { return }
        opener.open(url)
    }
}

/// What the output's buttons do.
struct OutputActions {
    var dismiss: () -> Void
    var confirmRewind: () -> Void

    @MainActor
    init(model: AppModel, sessionId: String) {
        dismiss = { model.dismissCommandOutput(sessionId: sessionId) }
        confirmRewind = { model.confirmRewind(sessionId: sessionId) }
    }
}

/// Rows of cells in a scrolling grid, with a note for rows left out.
struct OutputTable: View {
    let title: String
    let rows: [[String]]
    let hidden: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            if !title.isEmpty {
                Text(verbatim: title).font(Typography.secondary.weight(.semibold))
            }
            Scrolling {
                Grid(alignment: .leading, horizontalSpacing: Metrics.md, verticalSpacing: Metrics.xxs) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(verbatim: cell).font(Typography.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if hidden > 0 {
                Text(verbatim: "\(hidden) more not shown.")
                    .font(Typography.small).foregroundStyle(Palette.textTertiary)
            }
        }
    }
}

/// Its content at its own height up to `CommandOutputView.maxHeight`, scrolling past that.
struct Scrolling<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        // Asked for its ideal height (the content's), then held to the cap.
        ScrollView { content }
            .frame(maxHeight: CommandOutputView.maxHeight)
            .fixedSize(horizontal: false, vertical: true)
    }
}
