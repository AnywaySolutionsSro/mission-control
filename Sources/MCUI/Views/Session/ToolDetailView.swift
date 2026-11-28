import AppKit
import MCProtocol
import SwiftUI

/// A tool call's popover: what ran, on which file, its output or diff, and Copy.
struct ToolDetailView: View {
    static let width: CGFloat = 480

    let call: ToolCallRow
    var pasteboard: NSPasteboard = .general

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            header
            if let path = call.filePath, !path.isEmpty {
                Text(verbatim: path)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            content.fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(minLength: 0)
                Button(action: copy) {
                    PillLabel(title: "Copy", symbol: "doc.on.doc", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
            }
        }
        .padding(Metrics.lg)
        .frame(width: Self.width, alignment: .leading)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: call.symbol).foregroundStyle(ToolTone.of(call).ink)
            Text(verbatim: ToolText.displayName(call.name))
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
            Text(verbatim: ToolDetailText.outcome(call))
                .font(Typography.small)
                .foregroundStyle(ToolDetailText.outcomeColor(call.status))
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        let lines = call.detail.map(DiffLine.parse) ?? []
        if ToolText.isEdit(call) || call.symbol == "pencil", DiffLine.isDiff(lines) {
            DiffView(lines: lines)
        } else if let detail = call.detail, !detail.isEmpty {
            FullDetailWell(detail: RevealedText(text: detail, hadHiddenCharacters: false, truncated: false), hostTruncated: false)
        } else {
            FullDetailWell(detail: RevealedText(text: call.summary, hadHiddenCharacters: false, truncated: false), hostTruncated: false)
        }
    }

    func copy() {
        pasteboard.clearContents()
        pasteboard.setString(ToolText.copyText(call), forType: .string)
    }
}

/// The popover header's words and colour.
enum ToolDetailText {
    /// "succeeded in 95 ms", "running", "failed in 8.3 s".
    static func outcome(_ call: ToolCallRow) -> String {
        let word = ToolText.statusWord(call.status)
        return call.durationMs.map { "\(word) in \(ToolText.duration(ms: $0))" } ?? word
    }

    static func outcomeColor(_ status: ToolCall.Status) -> Color {
        switch status {
        case .running: Palette.accent
        case .succeeded: Palette.textSecondary
        case .failed: Palette.danger
        }
    }
}

/// A diff, line by line: additions on green, removals on red, wrapped, never scrolled sideways.
struct DiffView: View {
    let lines: [DiffLine]

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines, content: DiffLineView.init(line:))
            }
            .padding(.vertical, Metrics.sm)
        }
        .scrollIndicators(.visible)
        .frame(maxHeight: Metrics.fullDetailHeight)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }

    static func fill(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: Palette.successSoft
        case .removed: Palette.dangerSoft
        case .context: .clear
        }
    }

    static func ink(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: Palette.success
        case .removed: Palette.danger
        case .context: Palette.textPrimary
        }
    }
}

struct DiffLineView: View {
    let line: DiffLine

    var body: some View {
        Text(verbatim: Self.display(line.text))
            .font(Typography.monoSmall)
            .foregroundStyle(DiffView.ink(line.kind))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.horizontal, Metrics.md)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DiffView.fill(line.kind))
    }

    /// An empty line keeps its height.
    static func display(_ text: String) -> String {
        text.isEmpty ? " " : text
    }
}
