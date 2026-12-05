import MCProtocol
import SwiftUI

/// A question the agent asks (`AskUserQuestion`), wherever decisions show: "Claude asks · 40s",
/// then each question with its header chip and its options as flat buttons, an "Other…"
/// field, and Submit / Skip. One single-choice question is answered by a click; otherwise
/// Submit sends every answer at once. `1`–`4` pick in the active section, Escape skips.
///
/// Every string is pre-sanitized in `card.question` and drawn with `Text(verbatim:)`.
struct QuestionCardView: View {
    @Bindable var model: AppModel
    let card: DecisionCardModel
    let question: QuestionCardModel
    /// The inbox shows where the question comes from; the session view knows already.
    var showsSource = false
    var isSelected = false
    /// "1 of 3" when more decisions wait behind this one (session view).
    var position: (index: Int, count: Int)?

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
    }

    var body: some View {
        let draft = model.questionDraft(for: card.id)
        VStack(alignment: .leading, spacing: Metrics.md) {
            header
            ForEach(Array(question.sections.enumerated()), id: \.offset) { index, section in
                QuestionSectionView(
                    model: model, cardId: card.id, index: index, section: section, draft: draft,
                    showsKeys: index == draft.active)
            }
            actions
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(shape, fill: Layers.panel, stroke: isSelected ? Palette.accent.opacity(0.6) : Palette.strokeStrong)
        .contentShape(shape)
        .onTapGesture(perform: select)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: question, agent: agent)))
    }

    /// The session's agent, named in the header ("Codex asks · 40s").
    private var agent: AgentKind {
        model.agent(ofSession: card.sessionId)
    }

    static func accessibilityLabel(for question: QuestionCardModel, agent: AgentKind) -> String {
        AgentBadge.subject(for: agent) + " asks: " + question.title
    }

    static func waitingText(since: Date, now: Date, agent: AgentKind) -> String {
        AgentBadge.subject(for: agent) + " asks · " + Age.format(from: since, to: now)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "questionmark.bubble")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(verbatim: Self.waitingText(since: card.createdAt, now: model.now, agent: agent))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            if showsSource {
                ProjectBadge(
                    logos: model.logos, projectPath: model.projectPath(ofSession: card.sessionId), name: card.projectName,
                    size: 14)
                Text(verbatim: card.projectName + " · " + card.sessionName)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer(minLength: Metrics.sm)
            if let position {
                Chip(text: InlineApprovalCard.positionText(position), tone: .neutral, symbol: "square.stack")
            }
        }
        .lineLimit(1)
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm + 2) {
            if !question.answersOnClick || hasTypedAnswer {
                Button(action: submit) { PillLabel(title: "Submit", symbol: "arrow.up", key: "↩") }
                    .buttonStyle(PillStyle(kind: .primary))
                    .disabled(!model.canSubmitQuestion(card.id))
            }
            Button(action: skip) { PillLabel(title: "Skip", symbol: nil, key: "esc") }
                .buttonStyle(PillStyle(kind: .quiet))
                .disabled(!model.canAnswer)
            if !model.canAnswer {
                Chip(text: "offline · answer when connected", tone: .neutral, symbol: "wifi.slash")
            }
            Spacer(minLength: 0)
        }
    }

    /// The single-choice card shows Submit once the user typed their own answer.
    private var hasTypedAnswer: Bool {
        model.questionDraft(for: card.id).other.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    func select() {
        model.select(decision: card.id)
    }

    func submit() {
        model.submitQuestion(id: card.id)
    }

    func skip() {
        model.skipQuestion(id: card.id)
    }
}

/// One question of a card: header chip, the question, its options and "Other…".
struct QuestionSectionView: View {
    @Bindable var model: AppModel
    let cardId: UUID
    let index: Int
    let section: QuestionCardModel.Section
    let draft: QuestionDraft
    /// Number key hints on the options (this is the section the keys pick in).
    let showsKeys: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.sm) {
                if !section.header.isEmpty {
                    Chip(text: section.header, tone: .neutral, symbol: "questionmark", uppercase: true)
                }
                if section.multiSelect {
                    Text(verbatim: "Pick any")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            Text(verbatim: section.question)
                .font(Typography.title)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ForEach(Array(section.options.enumerated()), id: \.offset) { option, item in
                QuestionOptionButton(
                    model: model, cardId: cardId, section: index, option: option, item: item,
                    multiSelect: section.multiSelect, isPicked: draft.picks[draftIndex: index]?.contains(option) == true,
                    showsKey: showsKeys)
            }
            QuestionOtherField(model: model, cardId: cardId, section: index, secret: section.secret)
        }
    }
}

/// One option: a flat full-width button with its number, label, a subtle blue
/// "Recommended" tag and the description; a checkbox for multiple choice.
struct QuestionOptionButton: View {
    let model: AppModel
    let cardId: UUID
    let section: Int
    let option: Int
    let item: QuestionCardModel.Option
    let multiSelect: Bool
    let isPicked: Bool
    let showsKey: Bool

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    }

    var body: some View {
        Button(action: tap) {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.sm + 2) {
                if multiSelect {
                    Image(systemName: isPicked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isPicked ? Palette.accent : Palette.textTertiary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Metrics.sm) {
                        Text(verbatim: item.label)
                            .font(Typography.bodyEmphasis)
                            .foregroundStyle(Palette.textPrimary)
                        if item.recommended {
                            Text(verbatim: "Recommended")
                                .font(Typography.small.weight(.medium))
                                .foregroundStyle(Palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Palette.accentSoft, in: Capsule())
                        }
                    }
                    if let description = item.description {
                        Text(verbatim: description)
                            .font(Typography.secondary)
                            .foregroundStyle(Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Metrics.sm)
                if showsKey {
                    KeyCap(label: String(option + 1))
                }
            }
            .padding(.horizontal, Metrics.md)
            .padding(.vertical, Metrics.sm + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .flatLayer(
                shape, fill: isPicked ? Palette.accentSoft : Palette.neutralSoft,
                stroke: isPicked ? Palette.accent.opacity(0.5) : Palette.stroke)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!model.canAnswer)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(item, picked: isPicked)))
    }

    static func accessibilityLabel(_ item: QuestionCardModel.Option, picked: Bool) -> String {
        let tags = [item.recommended ? "recommended" : nil, picked ? "selected" : nil].compactMap { $0 }
        return ([item.label] + tags).joined(separator: ", ")
    }

    func tap() {
        model.pick(option: option, section: section, in: cardId)
    }
}

/// "Other…": the user's own answer. Joins `isTextInputFocused` while it has the keyboard,
/// so number keys and shortcuts type into it; Return submits when the card can be sent.
/// A secret's answer is typed into a secure field: never drawn, never copied out.
struct QuestionOtherField: View {
    @Bindable var model: AppModel
    let cardId: UUID
    let section: Int
    var secret = false
    @FocusState private var focused: Bool

    static let secretPlaceholder = "Secret answer…"

    var text: Binding<String> {
        Binding(get: read, set: write)
    }

    var body: some View {
        field
            .textFieldStyle(.plain)
            .font(Typography.body)
            .focused($focused)
            .onChange(of: focused, reportFocus)
            .onDisappear(perform: endEditing)
            .onSubmit(submit)
            .padding(.horizontal, Metrics.md)
            .frame(height: Metrics.pillHeight)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                    .strokeBorder(Palette.stroke, lineWidth: 1)
            )
            .disabled(!model.canAnswer)
    }

    @ViewBuilder private var field: some View {
        if secret {
            SecureField(Self.secretPlaceholder, text: text)
        } else {
            TextField("Other…", text: text)
        }
    }

    func read() -> String {
        model.questionDraft(for: cardId).other[draftIndex: section] ?? ""
    }

    func write(_ value: String) {
        model.setOther(value, section: section, in: cardId)
    }

    func reportFocus() {
        model.setEditing(.questionOther, focused)
    }

    func endEditing() {
        model.setEditing(.questionOther, false)
    }

    func submit() {
        model.submitQuestion(id: cardId)
    }
}

fileprivate extension Array {
    /// The element at `index`, or nil past either end.
    subscript(draftIndex index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
