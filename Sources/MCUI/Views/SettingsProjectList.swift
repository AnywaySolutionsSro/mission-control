import MCProtocol
import SwiftUI

/// Settings › Projects (P1): the projects the user added, the only ones sessions, the
/// supervisor and git can use. Removing one only takes it off the list (its folder stays
/// as it is) and offers an undo for a few seconds.
struct ProjectListCard: View {
    let model: AppModel

    static let undoSeconds: Duration = .seconds(6)
    /// How long the undo is offered (tests shorten it).
    var undoAfter = ProjectListCard.undoSeconds
    private var sources: ProjectSourcesModel { model.projectSources }

    var body: some View {
        SettingsCard(title: "Projects") {
            VStack(spacing: Metrics.xxs) {
                ForEach(sources.explicitProjects) { status in
                    ExplicitProjectRow(model: model, status: status)
                }
                if sources.statuses != nil, sources.explicitProjects.isEmpty {
                    SettingsNote(symbol: "square.stack.3d.up", text: "No projects yet: add one from the suggestions, or with + in the sidebar.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Metrics.md)
                }
            }
            if let removed = sources.removed {
                ProjectUndoBar(model: model, path: removed.path)
                    .task(id: removed, dismissLater)
            }
        }
    }

    func dismissLater() async {
        guard (try? await Task.sleep(for: undoAfter)) != nil else { return }
        sources.dismissUndo()
    }
}

/// One explicit project: its name, its path on the Studio, and Remove. A project outside
/// every folder source asks once more first: its removal can't be undone here.
struct ExplicitProjectRow: View {
    let model: AppModel
    let status: ProjectSourceStatus

    static let outsideWarning = "Outside your sources: removing it can’t be undone here."
    private var isConfirming: Bool { model.projectSources.confirmingRemoval == status.source.path }

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 13))
                .foregroundStyle(Palette.accent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: ProjectSourcesModel.name(of: status))
                    .font(Typography.body.weight(.medium))
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Text(verbatim: Self.detail(status, confirming: isConfirming))
                    .font(isConfirming ? Typography.small : Typography.monoSmall)
                    .foregroundStyle(status.problem == nil && !isConfirming ? Palette.textSecondary : Palette.warning)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Metrics.md)
            if isConfirming {
                Button(action: cancel) { PillLabel(title: "Keep", symbol: nil, key: nil) }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .fixedSize()
                Button(action: remove) { PillLabel(title: "Remove", symbol: nil, key: nil) }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
            } else {
                Button(action: remove) {
                    Image(systemName: "minus.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .help("Remove from Projects (the folder is not touched)")
            }
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 44)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }

    func remove() {
        model.removeProject(status)
    }

    func cancel() {
        model.projectSources.cancelRemoval()
    }

    /// The path (with its problem), or the warning while a removal waits for confirmation.
    static func detail(_ status: ProjectSourceStatus, confirming: Bool) -> String {
        if confirming { return outsideWarning }
        return status.problem.map { status.source.path + " · " + $0 } ?? status.source.path
    }
}

/// "Removed … · Undo", until it is used or times out.
struct ProjectUndoBar: View {
    let model: AppModel
    let path: String

    var body: some View {
        HStack(spacing: Metrics.sm) {
            SettingsNote(symbol: "arrow.uturn.backward.circle", text: "Removed \(path) from Projects. Its folder is untouched.")
            Spacer(minLength: Metrics.md)
            Button(action: undo) {
                PillLabel(title: "Undo", symbol: nil, key: "⌘Z")
            }
            .buttonStyle(PillStyle(kind: .outline))
            .keyboardShortcut(Self.shortcut(textFocused: model.isTextInputFocused))
            .fixedSize()
        }
    }

    /// ⌘Z, except while a text field (the path field) has the keyboard: there it undoes typing.
    static func shortcut(textFocused: Bool) -> KeyboardShortcut? {
        textFocused ? nil : KeyboardShortcut("z", modifiers: .command)
    }

    func undo() {
        model.undoProjectRemoval()
    }
}

/// Settings › Projects (P1): what the sources suggest. The list takes the keyboard: ↓ ↑
/// (or j k) move, Return (or a) adds; the row below then takes the added one's place, so
/// the keyboard never leaves the list and nothing else moves.
struct ProjectSuggestionsCard: View {
    let model: AppModel
    @FocusState private var focused: Bool

    private var sources: ProjectSourcesModel { model.projectSources }

    var body: some View {
        SettingsCard(title: "Suggestions") {
            VStack(spacing: Metrics.xxs) {
                ForEach(Array(sources.projectSuggestions.enumerated()), id: \.element.path) { index, project in
                    ProjectSuggestionRow(
                        model: model, project: project, index: index,
                        isHighlighted: index == sources.highlightedSuggestion && focused)
                }
                if sources.statuses != nil, sources.projectSuggestions.isEmpty {
                    SettingsNote(symbol: "checkmark.circle", text: "Nothing to suggest: the folders in your sources are projects already.")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Metrics.md)
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down, action: handle)
            .onChange(of: sources.suggestionsFocusToken, initial: true, focus)
            if let error = sources.projectError {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: error, color: Palette.danger)
            }
            Text("Repositories and other folders in your sources that aren’t projects yet. Hidden, build and tool folders, git worktrees and folders of them are never suggested.")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.handleSuggestionKey(KeyInput(event)) ? .handled : .ignored
    }

    func focus() {
        if sources.suggestionsFocusToken > 0 { focused = true }
    }
}

/// One suggestion: its name and path, and Add. A click puts the keyboard on it.
struct ProjectSuggestionRow: View {
    let model: AppModel
    let project: ProjectInfo
    let index: Int
    let isHighlighted: Bool

    private var isAdding: Bool { model.projectSources.addingProject == project.path }

    var body: some View {
        HStack(spacing: Metrics.md) {
            Image(systemName: "plus.square.dashed")
                .font(.system(size: 13))
                .foregroundStyle(Palette.textTertiary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: CardText.plain(project.name, maxLength: AppModel.Limits.name))
                        .font(Typography.body.weight(.medium))
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    // A plain folder (PRJ1): known before it is added.
                    if !project.isGitRepository {
                        NoGitTag()
                    }
                }
                Text(verbatim: CardText.plain(project.path, maxLength: AppModel.Limits.path))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Metrics.md)
            Button(action: add) {
                // Same width either way: the row never changes size.
                PillLabel(title: isAdding ? "Adding…" : "Add", symbol: nil, key: nil)
                    .frame(minWidth: 72)
            }
            .buttonStyle(PillStyle(kind: isHighlighted ? .primary : .outline))
            .disabled(model.projectSources.addingProject != nil)
            .fixedSize()
        }
        .padding(.horizontal, Metrics.md)
        .frame(height: 44)
        .background(isHighlighted ? Palette.accentSoft : Palette.well,
                    in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    func add() {
        model.projectSources.highlight(index)
        model.addProject(project.path)
    }

    func select() {
        model.projectSources.highlight(index)
    }
}
