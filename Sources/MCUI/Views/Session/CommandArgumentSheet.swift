import AppKit
import MCProtocol
import SwiftUI

/// The small sheet of a row that needs an argument (review target, a folder, a goal, what a
/// compact keeps). Return runs it when the text passes (`CommandArgument`); otherwise it
/// says why. The keyboard is always in it: its field, or a key catcher where the choice
/// takes no text. In a review, ←/→ (in an empty field) and ⌘1…⌘4 choose the target.
struct CommandArgumentSheet: View {
    let request: CommandArgumentRequest
    let actions: ArgumentActions

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Text(verbatim: CommandArgument.title(for: request.name)).font(Typography.title)
            if request.name == .review {
                Picker("Review", selection: Binding(get: { request.review }, set: actions.choose)) {
                    ForEach(CommandArgument.ReviewChoice.allCases, id: \.self) { choice in
                        Text(verbatim: choice.label).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            let prompt = CommandArgument.prompt(for: request.name, review: request.review)
            if prompt.isEmpty {
                HStack(spacing: 0) {
                    KeyCatcher(actions: keys).frame(width: 1, height: 1)
                    Text(verbatim: "Reviews the uncommitted changes. ←/→ or ⌘1–⌘4 choose another target.")
                        .font(Typography.secondary).foregroundStyle(Palette.textSecondary)
                }
            } else {
                PaletteField(text: request.text, placeholder: prompt, actions: keys)
                    .frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22)
                    .padding(Metrics.sm)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            }
            if let error = request.error {
                Text(verbatim: error).font(Typography.secondary).foregroundStyle(Palette.danger)
            }
            HStack {
                Spacer()
                Button("Cancel", action: actions.cancel).buttonStyle(PillStyle(kind: .quiet))
                Button("Run", action: actions.submit).buttonStyle(PillStyle(kind: .primary))
            }
        }
        .padding(Metrics.lg)
        .frame(width: 440)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
    }

    /// The field's and the catcher's keys; the target keys only in a review.
    var keys: PaletteFieldActions {
        let isReview = request.name == .review
        return PaletteFieldActions(
            onChange: actions.setText, onSubmit: actions.submit, onCancel: actions.cancel,
            onSide: isReview ? actions.moveTarget : nil, onDigit: isReview ? actions.chooseTarget : nil)
    }
}

/// What the argument sheet's keys and buttons do.
struct ArgumentActions {
    var setText: (String) -> Void
    var choose: @MainActor @Sendable (CommandArgument.ReviewChoice) -> Void
    var moveTarget: (Int) -> Void
    var chooseTarget: (Int) -> Void
    var submit: () -> Void
    var cancel: () -> Void

    @MainActor
    init(model: AppModel) {
        setText = model.setArgumentText
        choose = { model.chooseReviewTarget($0) }
        moveTarget = model.moveReviewTarget
        chooseTarget = { model.chooseReviewTarget(at: $0) }
        submit = model.submitArgument
        cancel = model.cancelArgument
    }
}
