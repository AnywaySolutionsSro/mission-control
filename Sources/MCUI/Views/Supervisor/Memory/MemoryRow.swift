import MCProtocol
import SwiftUI

/// One note: its kind and scope, "check" when it was not confirmed for 90 days, the text and a
/// decision's reason, cleaned, then what waits on the Studio or (selected) the row's keys on a
/// line of their own. While it is being edited, the field instead.
struct MemoryRow: View {
    let model: AppModel
    let note: MemoryNoteModel
    let isSelected: Bool
    let onTap: (UUID) -> Void

    private var memory: MemoryStore { model.supervisorPage.memory }

    var body: some View {
        if memory.editor?.noteId == note.id {
            NoteEditorField(model: model)
        } else {
            row
        }
    }

    private var row: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.sm) {
                Chip(text: MemoryStore.kindLabel(note.kind), tone: Self.tone(note.kind), symbol: nil)
                Text(verbatim: note.scopeLabel)
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                if note.isStale {
                    Chip(text: "check", tone: .signal, symbol: "clock.badge.questionmark")
                        .fixedSize()
                        .help(Self.staleHelp(note))
                }
                Spacer(minLength: 0)
            }
            Text(verbatim: note.text)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if let reason = note.reason {
                Text(verbatim: "Because " + reason)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(2)
            }
            // On a line of its own, so a narrow column never squeezes the chips.
            if let state = Self.state(note, in: memory) {
                Text(verbatim: state)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            } else if isSelected, let hint = Self.hint(note) {
                Text(verbatim: hint)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .padding(.horizontal, Metrics.sm)
        .padding(.vertical, Metrics.xs + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Palette.accentSoft : .clear, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func tap() {
        onTap(note.id)
    }

    static func tone(_ kind: MemoryKind) -> ChipTone {
        switch kind {
        case .fact: .neutral
        case .preference: .teal
        case .decision: .violet
        }
    }

    /// What waits on the Studio for this note, if anything.
    static func state(_ note: MemoryNoteModel, in memory: MemoryStore) -> String? {
        if memory.deleting.contains(note.id) { return "Deleting…" }
        if memory.saving.contains(note.id) { return "Saving…" }
        if memory.confirming.contains(note.id) { return "Confirming…" }
        return nil
    }

    /// The keys of the row the keyboard is on, from the catalog: "↩ confirm · E edit · ⌫ delete".
    static func hint(_ note: MemoryNoteModel) -> String? {
        let open = AssistantKeys.hint(for: .openNote, in: .memory).map { $0 + (note.isStale ? " confirm" : " edit") }
        let edit = note.isStale ? AssistantKeys.hint(for: .editNote, in: .memory).map { $0 + " edit" } : nil
        let delete = AssistantKeys.hint(for: .deleteNote, in: .memory).map { $0 + " delete" }
        return [open, edit, delete].compactMap { $0 }.joined(separator: " · ")
    }

    static func staleHelp(_ note: MemoryNoteModel) -> String {
        "Not confirmed since " + day(note.vouchedAt) + ". Press Return on it to confirm it still holds."
    }

    /// A day as the row names it, the same on every Mac: "3 Sep 2026" (UTC).
    static func day(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: "en_GB"), timeZone: .gmt))
    }
}

/// A note's text in a field: Return saves it (and confirms it), Escape keeps it as it was.
struct NoteEditorField: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            TextField("Note", text: text)
                .textFieldStyle(.roundedBorder)
                .font(Typography.secondary)
                .focused($focused)
                .onSubmit(model.commitNoteEditor)
                .onExitCommand(perform: model.cancelNoteEditor)
                .onAppear { focused = true }
            Text(verbatim: Self.hint)
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
        }
        .padding(.horizontal, Metrics.xs)
    }

    var text: Binding<String> {
        Binding(get: { model.supervisorPage.memory.editor?.text ?? "" }, set: { model.updateNoteEditor($0) })
    }

    /// "↩ save · esc keep as it was", from the catalog.
    static var hint: String {
        [
            AssistantKeys.hint(for: .confirm, in: .noteEditor).map { $0 + " save" },
            AssistantKeys.hint(for: .cancel, in: .noteEditor).map { $0 + " keep as it was" },
        ].compactMap { $0 }.joined(separator: " · ")
    }
}
