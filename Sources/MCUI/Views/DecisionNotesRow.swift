import SwiftUI

/// What a request asks beyond its command ("in background", "timeout 600 s", "sandbox
/// disabled"), as chips under the well. They are the host's words, never part of the command
/// text, so nothing a command says can pass for one. Nothing is drawn without notes.
struct DecisionNotesRow: View {
    let notes: [String]

    var body: some View {
        if !notes.isEmpty {
            HStack(spacing: Metrics.sm) {
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    Chip(text: note, tone: .signal, symbol: "exclamationmark.circle")
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: "Also: " + notes.joined(separator: ", ")))
        }
    }
}
