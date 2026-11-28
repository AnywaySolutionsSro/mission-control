import AppKit
import MCProtocol
import SwiftUI
import UniformTypeIdentifiers

/// The session view's composer: a flat floating layer with a multi-line editor, a row of
/// chips (agent, model, permission mode, context used) and the Send pill. Typing `/` lists
/// the agent's slash commands above it (↑/↓ move, Tab or Return accept, Escape closes).
///
/// The view owns no session state: the draft, focus and sending come in as bindings and
/// values, and Send calls `onSend` (the model sends the draft and clears it).
struct Composer: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    let agent: AgentKind
    let permissionMode: PermissionMode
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
    /// Control-Return: "send now" (the model decides what that means for the session).
    var onSendNow: (() -> Void)?
    let onSend: () -> Void
    @State var suggestions = SlashSuggestions()
    @State var isPickingFiles = false

    static let placeholder = "Ask, steer, or type / for a command"
    static let disconnected = "Disconnected"
    static let ended = "Session ended"

    var isEnabled: Bool { disabledReason == nil }

    var canSubmit: Bool {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let attachmentsReady = !attachments.contains(where: \.isRefused)
        return isEnabled && canSend && !isSending && (hasText || !attachments.isEmpty) && attachmentsReady
    }

    var visibleSuggestions: [SlashCommand] {
        isEnabled ? suggestions.items(for: text, agent: agent) : []
    }

    var body: some View {
        let items = visibleSuggestions
        VStack(alignment: .leading, spacing: Metrics.md) {
            if !attachments.isEmpty {
                AttachmentChipRow(attachments: attachments, onRemove: removeAttachment)
            }
            editor
            HStack(spacing: Metrics.sm) {
                if attachmentActions != nil, isEnabled {
                    AttachButton(action: pickFiles)
                }
                ComposerChips(
                    agent: agent, permissionMode: permissionMode, modelName: modelName, contextUsed: contextUsed,
                    menus: menus)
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
            if let menus, let open = menus.open, items.isEmpty {
                ComposerMenuPanel(menu: open, lifecycle: menus.lifecycle, actions: menus.actions)
                    .padding(.bottom, Metrics.sm)
                    .frame(height: 0, alignment: .bottom)
            } else if !items.isEmpty {
                SlashSuggestionList(
                    items: items, highlighted: suggestions.highlighted(in: items, text: text), onAccept: accept)
                    .padding(.bottom, Metrics.sm)
                    // A zero-height frame on the composer's top edge, bottom-aligned: the list grows upward.
                    .frame(height: 0, alignment: .bottom)
            }
        }
        .onDrop(of: AttachmentDrop.types, isTargeted: nil, perform: drop)
        .fileImporter(
            isPresented: $isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true,
            onCompletion: picked)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Message the session")
    }

    private var editor: some View {
        ComposerEditor(
            text: $text, isFocused: $isFocused, isEnabled: isEnabled, onSubmit: send, onCommand: handleKey,
            onPasteboard: pasteboardHandler,
            onSendNow: editorSendNow)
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

    /// The editor's Control-Return; without a handler it keeps AppKit's line break.
    var editorSendNow: (() -> Void)? {
        guard onSendNow != nil else { return nil }
        return sendNow
    }

    /// Control-Return: also without a draft (Claude then sends what it has queued).
    func sendNow() {
        guard isEnabled, canSend, !isSending else { return }
        onSendNow?()
    }

    /// The Send pill's tooltip: the composer's keys.
    static func sendHelp(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Return sends; Claude reads it after the current step. Control-Return sends now."
        case .codex, .unknown: "Return sends; Codex reads it after the current step."
        }
    }

    /// The editor's keys, for the suggestion list while it is open.
    func handleKey(_ command: EditorCommand) -> Bool {
        guard let outcome = suggestions.handle(command, text: text, items: visibleSuggestions) else { return false }
        suggestions = outcome.state
        if let replacement = outcome.text {
            text = replacement
        }
        return true
    }

    /// A clicked suggestion: its command goes into the editor, which keeps the keyboard.
    func accept(_ command: SlashCommand) {
        text = command.insertion
        suggestions = SlashSuggestions()
        isFocused = true
    }
}

/// The composer's chips: agent (Claude violet, Codex teal), model, permission mode and
/// context used. Model and context only when known. With a lifecycle, agent, model and
/// effort are menus (`LifecycleChips`).
struct ComposerChips: View {
    let agent: AgentKind
    let permissionMode: PermissionMode
    let modelName: String?
    let contextUsed: Double?
    var menus: ComposerMenus?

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
            ComposerChip(text: mode.title, tone: Self.tone(for: permissionMode), symbol: mode.symbol)
                .help(mode.title + ": " + mode.explanation)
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
    let items: [SlashCommand]
    let highlighted: Int
    let onAccept: (SlashCommand) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, command in
                SlashSuggestionRow(command: command, isHighlighted: index == highlighted, onAccept: onAccept)
            }
        }
        .padding(Metrics.xs + 2)
        .frame(width: 400, alignment: .leading)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }
}

struct SlashSuggestionRow: View {
    let command: SlashCommand
    let isHighlighted: Bool
    let onAccept: (SlashCommand) -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: Metrics.md) {
                Text(verbatim: command.text)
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
        .accessibilityLabel(command.text + ", " + command.summary)
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    func pick() {
        onAccept(command)
    }
}
