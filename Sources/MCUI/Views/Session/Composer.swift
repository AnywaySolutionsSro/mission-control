import AppKit
import MCProtocol
import SwiftUI
import UniformTypeIdentifiers

/// The session view's composer: a flat floating layer with a multi-line editor, a row of
/// chips (agent, model, permission mode, context used) and the Send pill. Typing `/` lists
/// the session's commands above it, ranked over its prebuilt rows (↑/↓ move, Tab or Return accept,
/// Escape closes); accepting one only fills the editor with `/name `, caret at the end.
/// Return sends whether or not the agent works; ⇧⇥ moves to the next permission mode.
///
/// The view owns no session state: the draft, focus and sending come in as bindings and
/// values, and Send calls `onSend` (the model sends the draft and clears it).
struct Composer: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let agent: AgentKind
    let permissionMode: PermissionMode
    /// The mode chip says the mode applies from the next turn (`AppModel.modeAppliesNextTurn`).
    var modeAppliesNextTurn = false
    /// The model's short name ("Opus"); its chip is hidden while nil.
    var modelName: String?
    /// The share of the context window used, 0...1; its chip is hidden while nil.
    var contextUsed: Double?
    /// False while the host would not take the message (for example mid-reconnect).
    var canSend = true
    /// True from Send until the host has the message.
    var isSending = false
    /// Why the composer is off ("Disconnected", "Session ended"); nil while it works.
    var disabledReason: String?
    /// A live session's model, effort and restart state: its chips become menus.
    var menus: ComposerMenus?
    /// Attachments shown as chips above the text (`AttachmentChips`).
    var attachments: [ComposerAttachment] = []
    /// Paste, drop and the paperclip add attachments only with these.
    var attachmentActions: AttachmentActions?
    /// ⇧⇥ and a click on the mode chip: the next permission mode (nil: the session has one).
    var onCycleMode: (() -> Void)?
    /// "Allow everything?" waiting for the user's yes, above the chips.
    var bypassConfirmation: BypassConfirmation?
    /// The session's prebuilt command rows (`AppModel.paletteIndex`); nil: the agent's
    /// fallback list.
    var commandIndex: PaletteIndex?
    /// Raised by the model when it fills the draft (a palette pick): caret to the end, or
    /// where `mentions.caret` says (a mention went in).
    var caretRequest = 0
    /// The `@` picker and the draft's mentions; nil: no mentions.
    var mentions: MentionActions?
    /// A key neither list took, for the key router (`AppModel.composerKey`): Escape, Tab,
    /// ⇧⇥ and the arrows. Nil: the composer's own handling only.
    var onKey: ((EditorCommand) -> Bool)?
    /// Whether the caret is at the end of the text, with nothing selected (for →).
    var caretAtEnd: (() -> Bool)?
    /// The draft's caret and selection, and the prompt history (`ComposerEditor`); nil:
    /// neither is kept.
    var draftKeeping: DraftKeeping?
    let onSend: () -> Void
    @State var suggestions = SlashSuggestions()
    @State var memo = SuggestionMemo()
    /// Raised by an accepted completion: caret to the end.
    @State var acceptedCount = 0
    @State var isPickingFiles = false

    static let placeholder = "Ask, steer, or type / for a command"
    static let disconnected = "Disconnected"
    static let ended = "Session ended"

    var isEnabled: Bool { disabledReason == nil }

    var canSubmit: Bool {
        // Stops at the first character that is not blank: no copy of a long draft per update.
        let hasText = text.contains { !$0.isWhitespace }
        let attachmentsReady = !attachments.contains(where: \.isRefused)
        return isEnabled && canSend && !isSending && (hasText || !attachments.isEmpty) && attachmentsReady
    }

    /// The `/` list for the text, ranked once per change of text, list state or rows.
    var listing: RankedRows {
        // A recalled prompt opens no list: ↑ / ↓ keep walking the history until the user types.
        guard isEnabled, draftKeeping?.isRecalled(text) != true else { return .none }
        return memo.listing(suggestions, text: text, index: commandIndex ?? CommandPalette.fallbackIndex(agent))
    }

    var visibleSuggestions: [PaletteRow] {
        listing.rows
    }

    @Environment(\.renderProbe) private var probe

    var body: some View {
        let _ = probe?.note(.composer)
        let listed = listing
        let items = listed.rows
        VStack(alignment: .leading, spacing: Metrics.md) {
            if !attachments.isEmpty {
                AttachmentChipRow(attachments: attachments, onRemove: removeAttachment)
            }
            editor
            if let bypassConfirmation {
                BypassConfirmBar(confirmation: bypassConfirmation)
            }
            HStack(spacing: Metrics.sm) {
                if attachmentActions != nil, isEnabled {
                    AttachButton(action: pickFiles)
                }
                ComposerChips(
                    agent: agent, permissionMode: permissionMode, modelName: modelName, contextUsed: contextUsed,
                    menus: menus, onCycleMode: isEnabled ? onCycleMode : nil, modeAppliesNextTurn: modeAppliesNextTurn)
                Spacer(minLength: Metrics.sm)
                SendPill(isSending: isSending, action: send)
                    // Sending stays at full strength (Send itself ignores it).
                    .disabled(!canSubmit && !isSending)
                    .help(Self.sendHelp(agent))
            }
        }
        .padding(.horizontal, Metrics.lg)
        .padding(.vertical, Metrics.md)
        // A click anywhere on the card focuses the editor: SwiftUI's hit-testing does not
        // always hand clicks to the AppKit text view inside a stack (the user could not click
        // into the composer at all); the model's focus request moves the keyboard directly.
        .contentShape(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous))
        .simultaneousGesture(TapGesture().onEnded(focusEditor))
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous),
            stroke: Interaction.focusRing(isFocused: isFocused && isEnabled, rest: Palette.strokeStrong), floating: true)
        .overlay(alignment: .topLeading) {
            if let picker = mentions?.picker {
                MentionPickerView(picker: picker, isSearching: mentions?.isSearching == true, onAccept: acceptMention)
                    .padding(.bottom, Metrics.sm)
                    .frame(height: 0, alignment: .bottom)
            } else if let menus, let open = menus.open, items.isEmpty {
                ComposerMenuPanel(
                    menu: open, lifecycle: menus.lifecycle, actions: menus.actions,
                    modelsFromCatalog: menus.modelsFromCatalog, effortsFromCatalog: menus.effortsFromCatalog)
                    .padding(.bottom, Metrics.sm)
                    .frame(height: 0, alignment: .bottom)
            } else if !items.isEmpty {
                SlashSuggestionList(
                    items: items, highlighted: suggestions.highlighted(in: items, text: text), hidden: listed.hidden,
                    onAccept: accept)
                    .padding(.bottom, Metrics.sm)
                    // A zero-height frame on the composer's top edge, bottom-aligned: the list grows upward.
                    .frame(height: 0, alignment: .bottom)
            }
        }
        .fileImporter(
            isPresented: $isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true,
            onCompletion: picked)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Message the session")
    }

    private var editor: some View {
        ComposerEditor(
            // No "send now": Return already sends into the running turn, and Control-Return
            // falls back to a line break.
            text: $text, isFocused: $isFocused, isEnabled: isEnabled, caretRequest: caretRequest &+ acceptedCount,
            caret: mentions?.caret, onSubmit: send, onCommand: handleKey, onPasteboard: pasteboardHandler,
            onCaret: isEnabled ? mentions?.caretMoved : nil, chips: chipRanges, selection: draftKeeping?.selection,
            onSelection: draftKeeping?.selectionMoved, onRecall: recallHandler)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(verbatim: disabledReason ?? Self.placeholder)
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textTertiary)
                        .allowsHitTesting(false)
                }
            }
            .opacity(isEnabled ? 1 : 0.55)
            .help(disabledReason ?? "")
    }

    /// ↑ / ↓ through the prompt history: never while the `@` picker is open, whatever it lists.
    var recallHandler: ((PromptRecall) -> Bool)? {
        guard isEnabled, mentions?.picker == nil else { return nil }
        return draftKeeping?.recall
    }

    /// A click on the card: the editor takes the keyboard (when it takes text at all).
    func focusEditor() {
        guard isEnabled else { return }
        isFocused = true
    }

    /// Sends the draft when there is one and the session takes it.
    func send() {
        guard canSubmit else { return }
        onSend()
    }

    /// The Send pill's tooltip: the composer's keys.
    static func sendHelp(_ agent: AgentKind) -> String {
        let name = AgentBadge.style(for: agent).label
        return "Return sends, also while \(name) works: it gets the message in its current step. ⇧⇥ changes the mode."
    }

    /// The editor's keys: the `@` picker's, then the suggestion list's while it is open,
    /// then the key router's (`onKey`), or ⇧⇥ for the mode without one.
    func handleKey(_ command: EditorCommand) -> Bool {
        if command == .right {
            return acceptByRightArrow()
        }
        if let mentions, mentions.key(command) {
            return true
        }
        guard let outcome = suggestions.handle(command, text: text, items: visibleSuggestions) else {
            if let onKey, isEnabled { return onKey(command) }
            return cycleMode(on: command)
        }
        suggestions = outcome.state
        if let replacement = outcome.text {
            fill(replacement)
        }
        return true
    }

    /// → accepts the highlighted row only with the caret at the end of the text; anywhere
    /// else, and with no list open, it moves the caret. The `@` picker's goes through the key
    /// router (`onKey`), which knows the caret; the `/` list is this view's own.
    func acceptByRightArrow() -> Bool {
        guard isEnabled else { return false }
        if mentions?.picker != nil {
            return onKey?(.right) ?? false
        }
        guard !visibleSuggestions.isEmpty, caretAtEnd?() == true else { return false }
        return acceptHighlighted()
    }

    /// Tab or → at the end of the line (the key router's `acceptCompletion`): the
    /// highlighted row fills the editor. False when no list is open.
    @discardableResult
    func acceptHighlighted() -> Bool {
        if let mentions, mentions.picker != nil {
            return mentions.key(.next)
        }
        guard let outcome = suggestions.acceptHighlighted(in: visibleSuggestions, text: text) else { return false }
        suggestions = outcome.state
        fill(outcome.text)
        return true
    }

    /// The editor shows `replacement` with the caret after it.
    private func fill(_ replacement: String) {
        text = replacement
        acceptedCount &+= 1
    }

    /// ⇧⇥ (the editor's `previous`) is always the mode key in the session composer, as in
    /// the agents' TUIs: it cycles the mode when the session has modes to cycle, and
    /// otherwise does nothing (it never moves focus out of the composer).
    func cycleMode(on command: EditorCommand) -> Bool {
        guard command == .previous else { return false }
        if isEnabled {
            onCycleMode?()
        }
        return true
    }

    /// A clicked mention row goes into the draft (the model puts the caret after it).
    func acceptMention(_ row: Int) {
        mentions?.accept(row)
    }

    /// The draft's mentions still in the text, as the editor's chip ranges.
    var chipRanges: [NSRange] {
        guard let mentions, !mentions.mentions.isEmpty else { return [] }
        return DraftMentions.ranges(of: mentions.mentions, in: text)
    }

    /// A clicked suggestion: its command goes into the editor, which keeps the keyboard.
    func accept(_ row: PaletteRow) {
        fill(row.insertion)
        suggestions = SlashSuggestions()
        isFocused = true
    }
}

/// The composer's chips: agent (Claude violet, Codex teal), model, permission mode and
/// context used. Model and context only when known. With a lifecycle, agent, model and
/// effort are menus (`LifecycleChips`); with `onCycleMode` the mode chip cycles the mode.
struct ComposerChips: View {
    let agent: AgentKind
    let permissionMode: PermissionMode
    let modelName: String?
    let contextUsed: Double?
    var menus: ComposerMenus?
    var onCycleMode: (() -> Void)?
    var modeAppliesNextTurn = false

    var body: some View {
        let agentStyle = AgentBadge.style(for: agent)
        let mode = PermissionModeStyle.of(permissionMode)
        HStack(spacing: Metrics.sm) {
            if let menus {
                LifecycleChips(lifecycle: menus.lifecycle, openMenu: menus.open, actions: menus.actions)

            } else {
                ComposerChip(text: agentStyle.label, tone: agentStyle.tone, symbol: agentStyle.symbol)
                if let modelName {
                    ComposerChip(text: modelName, tone: agentStyle.tone, symbol: nil)
                }
            }
            ModeChip(mode: permissionMode, onCycle: onCycleMode, appliesNextTurn: modeAppliesNextTurn)
            if let contextUsed {
                ComposerChip(text: Self.contextLabel(contextUsed), tone: .neutral, symbol: nil)
            }
        }
    }

    /// Only "Allow everything" stands out; the others read as plain settings.
    static func tone(for mode: PermissionMode) -> ChipTone {
        mode == .bypass ? .danger : .neutral
    }

    static func contextLabel(_ used: Double) -> String {
        let percent = Int((min(max(used, 0), 1) * 100).rounded())
        return "\(percent)% context"
    }
}

/// One capsule in the composer's chip row.
struct ComposerChip: View {
    let text: String
    let tone: ChipTone
    let symbol: String?
    /// A chevron marks a chip that opens a menu.
    var showsMenu = false

    var body: some View {
        HStack(spacing: Metrics.xs) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            }
            Text(verbatim: text).font(.system(size: 12, weight: .medium))
            if showsMenu {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold))
            }
        }

        .foregroundStyle(tone.foreground)
        .padding(.horizontal, 10)
        .padding(.vertical, Metrics.xs)
        .background(tone.background, in: Capsule())
        .lineLimit(1)
        .fixedSize()
    }
}

/// "Send ↩", or a spinner and "Sending" while the host takes the message.
struct SendPill: View {
    let isSending: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.xs + 2) {
                if isSending {
                    ProgressView().controlSize(.mini)
                    Text(verbatim: "Sending")
                } else {
                    Text(verbatim: "Send ↩")
                }
            }
        }
        .buttonStyle(PillStyle(kind: .primary))
        .accessibilityLabel(isSending ? "Sending" : "Send")
    }
}

/// The slash command list above the composer; the highlighted row is accent-tinted.
struct SlashSuggestionList: View {
    let items: [PaletteRow]
    let highlighted: Int
    /// Matches past the list's limit.
    let hidden: Int
    let onAccept: (PaletteRow) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, command in
                SlashSuggestionRow(command: command, isHighlighted: index == highlighted, onAccept: onAccept)
            }
            if hidden > 0 {
                Text(verbatim: "\(hidden) more. Keep typing, or ⌘K for all commands.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.sm + 2)
                    .padding(.vertical, Metrics.xxs)
            }
        }
        .padding(Metrics.xs + 2)
        .frame(width: 400, alignment: .leading)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
        // Opens and closes with the completion token; keys reach the editor from its first frame.
        .arrives(.completionOpen)
    }
}

struct SlashSuggestionRow: View {
    let command: PaletteRow
    let isHighlighted: Bool
    let onAccept: (PaletteRow) -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: Metrics.md) {
                Text(verbatim: command.title)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(isHighlighted ? Palette.accent : Palette.textPrimary)
                Text(verbatim: command.summary)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(isHighlighted ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command.title + ", " + command.summary)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    func pick() {
        onAccept(command)
    }
}
