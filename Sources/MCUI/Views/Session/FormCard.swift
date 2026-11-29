import MCProtocol
import SwiftUI

/// An MCP server asks the user for details through the agent (an elicitation): "Asks for
/// details · 40s", the server's message, the page it wants opened (shown as text, never
/// opened by Octopod), its fields, then Submit and Decline.
///
/// Submit stays disabled until every required field has a value that fits it
/// (`FormCardModel.answers`). A form the card cannot draw in full, one the host cut, or one
/// with a required field of a kind this version cannot show has no Submit: it can only be
/// declined, and a chip says why.
///
/// What the user enters is kept in the model per decision (`AppModel.formDrafts`), so a
/// rebuild of the card keeps it. The keys `y` and `a` only focus the card
/// (`AppModel.performApproval(_:)`). Its first field takes the keyboard only when asked once
/// (`cardFocusRequest`): never because the card became selected, never while the user types
/// elsewhere.
struct FormCard: View {
    @Bindable var model: AppModel
    let card: DecisionCardModel
    let form: FormCardModel
    var position: (index: Int, count: Int)?
    @FocusState private var focused: String?

    static let unsupportedField = "Octopod can't show this kind of field"

    static let submitIntent = ApprovalIntent.allow
    static let declineIntent = ApprovalIntent.deny

    static let offlineNote = "reconnecting · submit once connected"

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            header
            if !form.message.isEmpty {
                Text(verbatim: form.message)
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let url = form.url {
                FormLinkWell(url: url)
            }
            // By position: a decline-only form may repeat a key.
            ForEach(Array(form.fields.enumerated()), id: \.offset) { _, field in
                fieldRow(field)
            }
            if let reason = Self.declineOnlyReason(form, hostTruncated: card.hostTruncated) {
                Chip(text: reason, tone: .danger, symbol: "scissors")
            }
            actions
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(shape, fill: Layers.panel, stroke: Palette.accent.opacity(0.45))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(for: card)))
        .onAppear(perform: takeFocusIfAsked)
        .onChange(of: model.cardFocusRequest, takeFocusIfAsked)
        .onChange(of: focused, reportFocus)
        .onDisappear(perform: endEditing)
    }

    static func accessibilityLabel(for card: DecisionCardModel) -> String {
        "Asks for details: " + card.headline
    }

    static func waitingText(since: Date, now: Date) -> String {
        "Asks for details · " + Age.format(from: since, to: now)
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.accent)
            Text(verbatim: Self.waitingText(since: card.createdAt, now: model.now))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            Spacer(minLength: Metrics.sm)
            Text(verbatim: card.toolLabel)
                .font(Typography.chip)
                .tracking(Typography.chipTracking)
                .foregroundStyle(Palette.textTertiary)
            if let position {
                Chip(text: InlineApprovalCard.positionText(position), tone: .neutral, symbol: "square.stack")
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder private func fieldRow(_ field: FormCardModel.Field) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Text(verbatim: Self.labelText(field))
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
            switch field.kind {
            case .text, .number:
                TextField(field.kind == .number ? "Number" : "", text: text(field.key))
                    .textFieldStyle(.plain)
                    .font(Typography.body)
                    .focused($focused, equals: field.key)
                    .onSubmit(submit)
                    .padding(.horizontal, Metrics.md)
                    .frame(height: Metrics.pillHeight)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                            .strokeBorder(Palette.stroke, lineWidth: 1))
            case .boolean:
                Toggle(isOn: flag(field.key)) { Text(verbatim: field.label) }
                    .toggleStyle(.switch)
                    .labelsHidden()
            case .choice(let choices):
                Picker(selection: choice(field.key)) {
                    Text(verbatim: "Choose…").tag(Int?.none)
                    ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                        Text(verbatim: choice.label).tag(Int?.some(index))
                    }
                } label: {
                    Text(verbatim: field.label)
                }
                .labelsHidden()
                .fixedSize()
            case .unsupported:
                Text(verbatim: Self.unsupportedField)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .disabled(!model.canDecide)
    }

    static let cutReason = "can't be shown in full · decline or answer in the terminal"
    static let unsupportedReason = "asks for something Octopod can't fill in · decline or answer in the terminal"

    /// Why the form can only be declined, or nil when it can be submitted.
    static func declineOnlyReason(_ form: FormCardModel, hostTruncated: Bool) -> String? {
        if !form.isComplete || hostTruncated { return cutReason }
        return form.canBeAccepted ? nil : unsupportedReason
    }

    /// The field's label, with "required" when it must be filled in.
    static func labelText(_ field: FormCardModel.Field) -> String {
        field.required ? field.label + " · required" : field.label
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm + 2) {
            Group {
                if canSubmitHere {
                    Button(action: submit) {
                        PillLabel(title: "Submit", symbol: "arrow.up", key: Self.submitKey(focused))
                    }
                        .buttonStyle(PillStyle(kind: .approve))
                        .disabled(!form.canSubmit)
                }
                Button(action: decline) { PillLabel(title: "Decline", symbol: "xmark", key: nil) }
                    .buttonStyle(PillStyle(kind: .deny))
            }
            .disabled(!model.canDecide)
            ApprovalOfflineChip(canDecide: model.canDecide, isQueueing: model.isQueueing, needsConnection: canSubmitHere ? Self.offlineNote : nil)
            Spacer(minLength: 0)
        }
    }

    /// Submit is offered only for a form drawn in full that the host did not cut.
    private var canSubmitHere: Bool {
        model.canApprove(id: card.id)
    }

    /// "↩" only while a typed field has the keyboard: that is when Return submits.
    static func submitKey(_ focused: String?) -> String? {
        focused == nil ? nil : "↩"
    }

    // MARK: Bindings

    func text(_ key: String) -> Binding<String> {
        Binding(get: { model.formCard(for: card.id)?.text(key) ?? "" },
                set: { value in model.updateForm(id: card.id) { $0.setting(key, text: value) } })
    }

    func flag(_ key: String) -> Binding<Bool> {
        Binding(get: { model.formCard(for: card.id)?.flag(key) ?? false },
                set: { value in model.updateForm(id: card.id) { $0.setting(key, flag: value) } })
    }

    func choice(_ key: String) -> Binding<Int?> {
        Binding(get: { model.formCard(for: card.id)?.choice(key) },
                set: { value in model.updateForm(id: card.id) { $0.setting(key, choice: value) } })
    }

    // MARK: Actions

    func submit() {
        model.submitForm(id: card.id)
    }

    func decline() {
        model.decide(id: card.id, verdict: .deny)
    }

    /// The card was asked once to take the keyboard (`focusCard(id:)`): its first field takes
    /// it, unless the user is typing elsewhere by now.
    func takeFocusIfAsked() {
        guard model.takeCardFocus(id: card.id) else { return }
        focused = form.firstTypedKey
    }

    func reportFocus() {
        model.setEditing(.formField, focused != nil)
    }

    func endEditing() {
        model.setEditing(.formField, false)
    }
}

/// The page a form asks the user to open, as selectable text: Octopod never opens it.
struct FormLinkWell: View {
    let url: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: "link")
                .foregroundStyle(Palette.textTertiary)
            VStack(alignment: .leading, spacing: Metrics.xxs) {
                Text(verbatim: "Open this page yourself if you trust it")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                Text(verbatim: url)
                    .font(Typography.mono)
                    .foregroundStyle(Palette.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.md + 2)
        .padding(.vertical, Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: 1))
    }
}
