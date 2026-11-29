import MCProtocol
import SwiftUI

/// What the composer needs for the `@` picker: the open picker, the draft's mentions (drawn as
/// chips), where the caret goes after an accept, and the model's intents. Every key is
/// decided by the model on its state at the moment of the key.
struct MentionActions {
    var picker: MentionPicker?
    var isSearching = false
    var mentions: [Mention] = []
    var caret: ComposerCaret?
    let caretMoved: (String, Int?) -> Void
    let key: (EditorCommand) -> Bool
    let accept: (Int) -> Void

    init(
        picker: MentionPicker?, isSearching: Bool = false, mentions: [Mention] = [], caret: ComposerCaret? = nil,
        caretMoved: @escaping (String, Int?) -> Void, key: @escaping (EditorCommand) -> Bool, accept: @escaping (Int) -> Void
    ) {
        self.picker = picker
        self.isSearching = isSearching
        self.mentions = mentions
        self.caret = caret
        self.caretMoved = caretMoved
        self.key = key
        self.accept = accept
    }

    /// The shown session's picker and mentions, sending to `model`.
    @MainActor
    init(model: AppModel, sessionId: String) {
        let picker = model.mentionPicker?.sessionId == sessionId ? model.mentionPicker : nil
        self.init(
            picker: picker, isSearching: picker != nil && model.isSearchingMentions,
            mentions: model.composerMentions[sessionId] ?? [], caret: model.composerCaret,
            caretMoved: { model.composerCaretMoved(sessionId: sessionId, text: $0, caret: $1) },
            key: model.mentionKey, accept: { model.acceptMention(at: $0) })
    }
}

/// The `@` list above the composer: files first, then agents or skills. Paths are the host's
/// text, drawn with any hidden character as a visible token (`MentionPicker.label`); such a
/// row says so and cannot be picked. The highlighted row is accent-tinted. At most
/// `visibleRows` rows show at once: a window that moves with the highlight, so it is always
/// in view (from the first frame), with "9–16 of 20" under it. VoiceOver hears the list
/// open, each new highlight and the note.
struct MentionPickerView: View {
    let picker: MentionPicker
    var isSearching = false
    let onAccept: (Int) -> Void
    /// Tells VoiceOver; tests listen instead.
    var announce: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    static let width: CGFloat = 440
    static let rowHeight: CGFloat = 28
    static let visibleRows = 8

    /// The rows shown for `count` rows with `selection` highlighted: the first `visibleRows`,
    /// or the `visibleRows` ending at the highlight once it moves past them.
    static func window(count: Int, selection: Int) -> Range<Int> {
        let shown = min(max(count, 0), visibleRows)
        let start = min(max(selection - visibleRows + 1, 0), max(count - shown, 0))
        return start..<(start + shown)
    }

    /// "9–16 of 20" while not every row shows.
    static func position(of window: Range<Int>, count: Int) -> String? {
        guard window.count < count else { return nil }
        return "\(window.lowerBound + 1)–\(window.upperBound) of \(count)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            if !picker.rows.isEmpty {
                rows
            }
            if let note {
                Text(verbatim: note)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.sm + 2)
                    .padding(.vertical, Metrics.xxs)
            }
        }
        .padding(Metrics.xs + 2)
        .frame(width: Self.width, alignment: .leading)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mentions")
        .onAppear { say(Self.openedAnnouncement(rows: picker.rows.count)) }
        .onChange(of: picker.selection) { say(highlighted) }
        .onChange(of: note) { say(note) }
        // Opens and closes with the completion token; the rows take keys from its first frame.
        .arrives(.completionOpen)
    }

    private var rows: some View {
        let window = Self.window(count: picker.rows.count, selection: picker.selection)
        return VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(window, id: \.self) { index in
                MentionRowView(
                    mention: picker.rows[index], index: index, isHighlighted: index == picker.selection, onAccept: onAccept)
                    .frame(height: Self.rowHeight)
            }
            if let position = Self.position(of: window, count: picker.rows.count) {
                Text(verbatim: position)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.sm + 2)
            }
        }
    }

    /// Under the rows: the search still running, or why the list is empty.
    var note: String? {
        if isSearching { return "Searching files…" }
        return picker.rows.isEmpty ? "No matches" : nil
    }

    /// The highlighted row as VoiceOver reads it.
    var highlighted: String? {
        guard picker.rows.indices.contains(picker.selection) else { return nil }
        return MentionRowView.spoken(picker.rows[picker.selection])
    }

    static func openedAnnouncement(rows: Int) -> String {
        rows == 1 ? "1 mention" : "\(rows) mentions"
    }

    private func say(_ text: String?) {
        guard let text else { return }
        announce(text)
    }
}

struct MentionRowView: View {
    let mention: Mention
    let index: Int
    let isHighlighted: Bool
    let onAccept: (Int) -> Void

    var body: some View {
        let label = MentionPicker.label(for: mention)
        let acceptable = MentionPicker.isAcceptable(mention, label: label)
        Button(action: pick) {
            HStack(spacing: Metrics.md) {
                Image(systemName: Self.symbol(for: mention))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
                    .frame(width: 14)
                Text(verbatim: label.text)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(isHighlighted ? Palette.accent : Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Metrics.sm)
                Text(verbatim: acceptable ? Self.kindLabel(for: mention) : "Hidden characters")
                    .font(Typography.small)
                    .foregroundStyle(acceptable ? Palette.textTertiary : Palette.danger)
                    .fixedSize()
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(
                isHighlighted ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A click must not take the keyboard from the composer (its picker would close first).
        .focusable(false)
        .help(label.text)
        .accessibilityLabel(Self.spoken(mention, label: label))
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    /// What VoiceOver says for a row: its text and kind, or that it can't be picked.
    static func spoken(_ mention: Mention, label: RevealedText? = nil) -> String {
        let label = label ?? MentionPicker.label(for: mention)
        let acceptable = MentionPicker.isAcceptable(mention, label: label)
        return label.text + ", " + (acceptable ? kindLabel(for: mention) : "hidden characters")
    }

    /// A click: the row goes into the draft.
    func pick() {
        onAccept(index)
    }

    static func isFolder(_ mention: Mention) -> Bool {
        mention.path?.hasSuffix("/") == true
    }

    static func symbol(for mention: Mention) -> String {
        switch mention.kind {
        case .file: isFolder(mention) ? "folder" : "doc"
        case .agent: "person.crop.circle"
        case .skill: "sparkles"
        case .app: "square.grid.2x2"
        case .image, .unknown: "at"
        }
    }

    static func kindLabel(for mention: Mention) -> String {
        switch mention.kind {
        case .file: isFolder(mention) ? "Folder" : "File"
        case .agent: "Agent"
        case .skill: "Skill"
        case .app: "App"
        case .image, .unknown: "Mention"
        }
    }
}
