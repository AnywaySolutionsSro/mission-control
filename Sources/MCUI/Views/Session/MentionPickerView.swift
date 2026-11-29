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
/// row says so and cannot be picked. The highlighted row is accent-tinted.
struct MentionPickerView: View {
    let picker: MentionPicker
    var isSearching = false
    let onAccept: (Int) -> Void

    static let width: CGFloat = 440

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(Array(picker.rows.enumerated()), id: \.offset) { index, mention in
                MentionRowView(mention: mention, index: index, isHighlighted: index == picker.selection, onAccept: onAccept)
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
    }

    /// Under the rows: the search still running, or why the list is empty.
    var note: String? {
        if isSearching { return "Searching files…" }
        return picker.rows.isEmpty ? "No matches" : nil
    }
}

struct MentionRowView: View {
    let mention: Mention
    let index: Int
    let isHighlighted: Bool
    let onAccept: (Int) -> Void

    var body: some View {
        let label = MentionPicker.label(for: mention)
        let acceptable = MentionPicker.isAcceptable(mention)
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
        .help(label.text)
        .accessibilityLabel(label.text + ", " + (acceptable ? Self.kindLabel(for: mention) : "hidden characters"))
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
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
        case .image, .app, .unknown: "at"
        }
    }

    static func kindLabel(for mention: Mention) -> String {
        switch mention.kind {
        case .file: isFolder(mention) ? "Folder" : "File"
        case .agent: "Agent"
        case .skill: "Skill"
        case .image, .app, .unknown: "Mention"
        }
    }
}
