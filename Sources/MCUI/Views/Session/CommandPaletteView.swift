import AppKit
import MCProtocol
import SwiftUI

/// What a `PaletteField` does with its keys and text.
struct PaletteFieldActions {
    var onChange: (String) -> Void
    /// Return.
    var onSubmit: () -> Void
    /// Escape.
    var onCancel: () -> Void
    /// ↑ (-1) and ↓ (+1); nil leaves them to the field.
    var onMove: ((Int) -> Void)?
}

/// The palette's and the argument sheet's one-line field. It takes the keyboard as soon as it
/// is in a window, so keys typed while the palette appears land in it.
struct PaletteField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let actions: PaletteFieldActions

    func makeCoordinator() -> PaletteFieldCoordinator {
        PaletteFieldCoordinator(actions: actions)
    }

    func makeNSView(context: Context) -> NSTextField {
        context.coordinator.field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.actions = actions
        context.coordinator.sync(text: text, placeholder: placeholder)
    }
}

@MainActor
final class PaletteFieldCoordinator: NSObject, NSTextFieldDelegate {
    var actions: PaletteFieldActions
    let field = KeyboardTakingField(string: "")

    init(actions: PaletteFieldActions) {
        self.actions = actions
        super.init()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 15)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = self
    }

    func sync(text: String, placeholder: String) {
        if field.stringValue != text {
            field.stringValue = text
        }
        field.placeholderString = placeholder
    }

    func controlTextDidChange(_ notification: Notification) {
        actions.onChange(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        perform(selector)
    }

    /// Return submits, Escape cancels, ↑/↓ move when the owner takes them.
    func perform(_ selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): actions.onSubmit()
        case #selector(NSResponder.cancelOperation(_:)): actions.onCancel()
        case #selector(NSResponder.moveUp(_:)): return move(-1)
        case #selector(NSResponder.moveDown(_:)): return move(1)
        default: return false
        }
        return true
    }

    private func move(_ offset: Int) -> Bool {
        guard let onMove = actions.onMove else { return false }
        onMove(offset)
        return true
    }
}

/// A text field that takes the keyboard when it enters a window.
final class KeyboardTakingField: NSTextField {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }
}

/// The command palette (⌘K) over the open session: a field, then the session's commands in
/// sections (Octopod, Commands, Skills, Agents). ↑/↓ move, Return chooses, Escape closes.
/// Each row says what it does; a row that changes the user's settings says so, and one
/// that needs a terminal is marked.
struct CommandPaletteView: View {
    let state: PaletteState
    let actions: PaletteActions

    static let width: CGFloat = 560
    static let listHeight: CGFloat = 340

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "command").foregroundStyle(Palette.textTertiary)
                PaletteField(
                    text: state.query, placeholder: "Run a command, or find one",
                    actions: PaletteFieldActions(
                        onChange: actions.setQuery, onSubmit: actions.chooseHighlighted, onCancel: actions.close,
                        onMove: actions.move))
                    .frame(height: 22)
            }
            .padding(Metrics.md)
            Divider()
            list
        }
        .frame(width: Self.width)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command palette")
    }

    @ViewBuilder private var list: some View {
        if state.rows.isEmpty {
            Text(verbatim: "No command matches.")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.md)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Metrics.xxs) {
                        ForEach(Array(state.rows.enumerated()), id: \.element.id) { index, row in
                            if Self.startsSection(at: index, in: state.rows) {
                                PaletteSectionHeader(title: row.section)
                            }
                            PaletteRowView(row: row, index: index, isHighlighted: index == state.selection, onChoose: actions.choose)
                                .id(row.id)
                        }
                    }
                    .padding(Metrics.xs + 2)
                }
                .frame(maxHeight: Self.listHeight)
                .onChange(of: state.selection) { _, selection in
                    proxy.scrollTo(state.rows[min(selection, state.rows.count - 1)].id)
                }
            }
        }
    }

    /// The row's section differs from the row above it.
    static func startsSection(at index: Int, in rows: [PaletteRow]) -> Bool {
        index == 0 || rows[index - 1].section != rows[index].section
    }
}

/// What the palette's keys and clicks do (the model's palette intents).
struct PaletteActions {
    var setQuery: (String) -> Void
    var move: (Int) -> Void
    var choose: (Int) -> Void
    var chooseHighlighted: () -> Void
    var close: () -> Void

    @MainActor
    init(model: AppModel) {
        setQuery = model.setPaletteQuery
        move = model.movePaletteSelection
        choose = { model.choosePaletteRow(at: $0) }
        chooseHighlighted = { model.choosePaletteRow() }
        close = model.closePalette
    }
}

struct PaletteSectionHeader: View {
    let title: String

    var body: some View {
        Text(verbatim: title.uppercased())
            .font(Typography.section)
            .foregroundStyle(Palette.textTertiary)
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.top, Metrics.sm)
            .padding(.bottom, Metrics.xxs)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PaletteRowView: View {
    let row: PaletteRow
    let index: Int
    let isHighlighted: Bool
    let onChoose: (Int) -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Metrics.md) {
                Text(verbatim: row.title)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(isHighlighted ? Palette.accent : Palette.textPrimary)
                Text(verbatim: row.summary)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let badge = Self.badge(for: row) {
                    Text(verbatim: badge.text)
                        .font(Typography.small)
                        .foregroundStyle(badge.isCaution ? Palette.warning : Palette.textTertiary)
                }
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(
                isHighlighted ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.accessibilityText(for: row))
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    func choose() {
        onChoose(index)
    }

    /// The caution first; then "Terminal" for a row that opens one, "Asks…" for one that
    /// needs an argument.
    static func badge(for row: PaletteRow) -> (text: String, isCaution: Bool)? {
        if let caution = row.caution { return (caution, true) }
        switch row.action {
        case .openTerminal: return ("Opens a terminal", false)
        case .needsArgument: return ("Asks for details", false)
        default: return nil
        }
    }

    static func accessibilityText(for row: PaletteRow) -> String {
        [row.title, row.summary, badge(for: row)?.text].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The small sheet of a row that needs an argument (review target, a folder, a goal).
/// Return runs it when the text passes (`CommandArgument`); otherwise it says why.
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
            if !prompt.isEmpty {
                PaletteField(
                    text: request.text, placeholder: prompt,
                    actions: PaletteFieldActions(
                        onChange: actions.setText, onSubmit: actions.submit, onCancel: actions.cancel, onMove: nil))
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
                    .keyboardShortcut(.cancelAction)
                Button("Run", action: actions.submit).buttonStyle(PillStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Metrics.lg)
        .frame(width: 440)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
    }
}

/// What the argument sheet's keys and buttons do.
struct ArgumentActions {
    var setText: (String) -> Void
    var choose: @MainActor @Sendable (CommandArgument.ReviewChoice) -> Void
    var submit: () -> Void
    var cancel: () -> Void

    @MainActor
    init(model: AppModel) {
        setText = model.setArgumentText
        choose = { model.chooseReviewTarget($0) }
        submit = model.submitArgument
        cancel = model.cancelArgument
    }
}
