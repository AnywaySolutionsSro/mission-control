import MCProtocol
import SwiftUI

/// An `AskUserQuestion` call in the conversation: each question the agent asked and what the
/// user answered ("Skipped" when they skipped, "Waiting for your answer" until then),
/// never the tool's JSON. Leading, on a panel layer like the agent's replies.
struct QuestionExchangeView: View {
    let call: ToolCallRow
    let question: QuestionCardModel
    /// The session's agent, as the conversation names it ("Claude", "Codex").
    let agentName: String

    var body: some View {
        BubbleColumn(fraction: BubbleText.assistantWidthFraction, alignment: .leading) {
            VStack(alignment: .leading, spacing: Metrics.md) {
                ForEach(Array(question.sections.enumerated()), id: \.offset) { _, section in
                    sectionView(section)
                }
            }
            .padding(.horizontal, BubbleText.horizontalPadding)
            .padding(.vertical, BubbleText.verticalPadding)
            .flatLayer(BubbleShape.assistant())
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(question, status: call.status, agentName: agentName)))
    }

    private func sectionView(_ section: QuestionCardModel.Section) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs + 2) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "questionmark.bubble")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                Text(verbatim: Self.caption(section, agentName: agentName))
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.textTertiary)
            }
            Text(verbatim: section.question)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(verbatim: Self.answerLine(section, status: call.status))
                .font(Typography.body)
                .foregroundStyle(section.answer == nil ? Palette.textTertiary : Palette.accent)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    /// "Claude asked · RESTORE", or without a header "Claude asked".
    static func caption(_ section: QuestionCardModel.Section, agentName: String) -> String {
        section.header.isEmpty ? agentName + " asked" : agentName + " asked · " + section.header.uppercased()
    }

    /// "→ the answer", or where the question stands without one.
    static func answerLine(_ section: QuestionCardModel.Section, status: ToolCall.Status) -> String {
        if let answer = section.answer { return "→ " + answer }
        switch status {
        case .running: return "Waiting for your answer"
        case .failed: return "Skipped"
        case .succeeded: return "No answer"
        }
    }

    static func accessibilityLabel(_ question: QuestionCardModel, status: ToolCall.Status, agentName: String) -> String {
        question.sections
            .map { agentName + " asked: " + $0.question + ". " + answerLine($0, status: status) }
            .joined(separator: " ")
    }
}
