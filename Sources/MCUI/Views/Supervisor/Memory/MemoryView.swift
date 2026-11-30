import MCProtocol
import SwiftUI

/// The memory view (spec §9): every note the Supervisor is shown, global first, then each
/// project's, filtered by kind and scope on this Mac. A click on a row puts the keyboard on the
/// list; then `j`/`k` move, Return confirms a note marked "check" (or edits it), `e` edits,
/// ⌫ deletes (with Undo) and Escape leaves. "Copy as Markdown" copies every note, without ids.
/// Nothing here takes the keyboard by itself.
struct MemoryView: View {
    let model: AppModel
    /// Where "Copy as Markdown" writes: the general pasteboard; tests pass their own.
    var pasteboard = SuggestionPasteboard(pasteboard: .general)
    @FocusState private var focused: Bool

    private var memory: MemoryStore { model.supervisorPage.memory }

    var body: some View {
        let all = model.memoryNotes
        let shown = memory.shown(all)
        VStack(alignment: .leading, spacing: Metrics.sm) {
            header(count: all.count)
            MemoryFilters(model: model, projects: MemoryStore.projects(in: all))
            if let quiet = Self.quietText(model, all: all, shown: shown) {
                Text(verbatim: quiet)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.xs)
            }
            list(shown)
            if memory.more > 0 {
                Text(verbatim: Self.moreText(memory.more))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.horizontal, Metrics.xs)
            }
        }
        .onAppear(perform: model.openMemory)
        .onDisappear(perform: model.closeMemory)
    }

    private func header(count: Int) -> some View {
        HStack(spacing: Metrics.sm) {
            SectionLabel(title: "Memory")
            Text(verbatim: "\(count)")
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
            Spacer(minLength: Metrics.sm)
            Button(action: copy) {
                PillLabel(title: "Copy as Markdown", symbol: "doc.on.doc", key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .disabled(count == 0)
            .help("Copy every note, with its kind and reason, as Markdown")
        }
        .padding(.horizontal, Metrics.xs)
    }

    private func list(_ shown: [MemoryNoteModel]) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(shown) { note in
                MemoryRow(model: model, note: note, isSelected: memory.hasKeyboard && memory.selection == note.id, onTap: take)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: .down, action: handle)
        .onChange(of: focused, focusMoved)
        .onChange(of: memory.hasKeyboard, initial: true) { _, has in
            if focused != has { focused = has }
        }
        .onChange(of: model.blurToken, blurred)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Notes")
    }

    /// A click on a row: the list takes the keyboard, on that row.
    func take(_ id: UUID) {
        model.takeMemory(row: id)
        focused = true
    }

    /// The list gained or lost the keyboard (a click elsewhere, Tab): the store follows.
    func focusMoved(_ old: Bool, _ has: Bool) {
        memory.hasKeyboard = has
    }

    /// The window let go of the keyboard: the list lets go too.
    func blurred() {
        focused = false
        memory.hasKeyboard = false
    }

    func copy() {
        pasteboard.write(model.memoryMarkdown)
        model.showToast(.info, Self.copiedMessage)
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.memoryKey(KeyInput(event)) ? .handled : .ignored
    }

    static let copiedMessage = "Every note copied as Markdown"
    static let loadingText = "Reading the notes…"
    static let emptyText = "Nothing remembered yet. Save a note from a card, or on a project's page."
    static let noMatchText = "No note matches these filters."

    /// What the list says instead of, or above, its rows.
    static func quietText(_ model: AppModel, all: [MemoryNoteModel], shown: [MemoryNoteModel]) -> String? {
        let memory = model.supervisorPage.memory
        if ClientMessage.openMemory.isServed(by: model.hostFeatures), !memory.hasLoaded { return loadingText }
        if all.isEmpty { return emptyText }
        return shown.isEmpty ? noMatchText : nil
    }

    static func moreText(_ more: Int) -> String {
        more == 1 ? "1 more note is not listed." : "\(more) more notes are not listed."
    }
}

/// Kind and scope, as two menus; the list is filtered here, nothing is asked of the Studio.
struct MemoryFilters: View {
    let model: AppModel
    let projects: [(path: String, name: String)]

    private var memory: MemoryStore { model.supervisorPage.memory }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Menu {
                kindChoice(nil)
                ForEach(Self.kinds, id: \.self, content: kindChoice)
            } label: {
                Chip(text: Self.kindTitle(memory.kindFilter), tone: memory.kindFilter == nil ? .neutral : .accent, symbol: "tag")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            Menu {
                scopeChoice(.all)
                scopeChoice(.global)
                ForEach(projects.map { $0.path }, id: \.self, content: projectChoice)
            } label: {
                Chip(text: Self.scopeTitle(memory.scopeFilter, projects: projects), tone: memory.scopeFilter == .all ? .neutral : .accent, symbol: "scope")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Metrics.xs)
    }

    static let kinds: [MemoryKind] = [.fact, .preference, .decision]

    /// A row of the kind menu: its title, and it sets that filter.
    func kindChoice(_ kind: MemoryKind?) -> ChoiceButton<MemoryKind?, Text> {
        ChoiceButton(value: kind, choose: setKind) { Text(verbatim: Self.kindTitle(kind)) }
    }

    /// A row of the scope menu: its title, and it sets that filter.
    func scopeChoice(_ scope: MemoryScopeFilter) -> ChoiceButton<MemoryScopeFilter, Text> {
        ChoiceButton(value: scope, choose: setScope) { Text(verbatim: Self.scopeTitle(scope, projects: projects)) }
    }

    /// A project's row of the scope menu.
    func projectChoice(_ path: String) -> ChoiceButton<MemoryScopeFilter, Text> {
        scopeChoice(.project(path))
    }

    func setKind(_ kind: MemoryKind?) {
        memory.kindFilter = kind
    }

    func setScope(_ scope: MemoryScopeFilter) {
        memory.scopeFilter = scope
    }

    static func kindTitle(_ kind: MemoryKind?) -> String {
        kind.map(MemoryStore.kindLabel) ?? "All kinds"
    }

    static func scopeTitle(_ scope: MemoryScopeFilter, projects: [(path: String, name: String)]) -> String {
        switch scope {
        case .all: "Every scope"
        case .global: "Global"
        case .project(let path): projects.first { $0.path == path }?.name ?? CardText.projectName(path)
        }
    }
}
