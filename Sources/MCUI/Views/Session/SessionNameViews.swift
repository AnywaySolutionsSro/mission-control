import MCProtocol
import SwiftUI

/// The session header's name. A click on it names the session (W4-NAME, ⌘⇧R); with sibling
/// sessions in its project a chevron beside it drops down their list (a second way to
/// switch, beside the sidebar and ⌘] / ⌘[). A name the user gave is followed, small, by the
/// session's short id. An ended session's name is only shown.
struct SessionNameSwitcher: View {
    let model: AppModel
    let session: SessionRowModel
    let siblings: [SessionRowModel]
    var canRename = true
    @State private var isOpen = false

    var body: some View {
        HStack(spacing: Metrics.xs + 1) {
            if canRename {
                Button(action: rename) { name }
                    .buttonStyle(.plain)
                    .help(Self.renameHelp(session.handle))
            } else {
                name.help(session.handle)
            }
            if siblings.count > 1 {
                Button(action: toggle) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textTertiary)
                        .padding(Metrics.xs)
                        .contentShape(Rectangle())
                        .padding(-Metrics.xs)
                }
                .buttonStyle(.plain)
                .help(Self.help(count: siblings.count))
                .popover(isPresented: $isOpen, arrowEdge: .bottom, content: list)
            }
        }
    }

    private var name: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.xs + 2) {
            Text(verbatim: session.name)
                .font(SessionNameStyle.font(session, mono: Typography.mono, text: Typography.title).weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(SessionNameStyle.truncation(session))
            if session.title != nil {
                Text(verbatim: session.shortHandle)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .contentShape(Rectangle())
    }

    func list() -> some View {
        SessionPeekList(
            model: model, projectPath: session.projectPath, title: session.projectName,
            rows: siblings, currentId: session.id, onPick: pick
        )
        .presentationBackground(Layers.sheet)
    }

    func toggle() {
        isOpen.toggle()
    }

    func rename() {
        model.beginRename(sessionId: session.id)
    }

    func pick(_ id: String) {
        isOpen = false
        model.switchToSession(id)
    }

    /// "Switch to another of this project's 3 sessions (⌘] / ⌘[)".
    static func help(count: Int) -> String {
        "Switch to another of this project's \(count) sessions (⌘] / ⌘[)"
    }

    /// "atelier-7f3a2c · click to rename (⌘⇧R)".
    static func renameHelp(_ handle: String) -> String {
        handle + " · click to rename (⌘⇧R)"
    }
}

/// A session's context menu (the sidebar's rows, the Sessions list's cards): Rename… opens
/// the session with its header's name field ready.
struct SessionContextMenu: View {
    let model: AppModel
    let sessionId: String

    var body: some View {
        Button("Rename…", action: rename)
    }

    func rename() {
        model.beginRename(sessionId: sessionId)
    }
}

/// Tmux names read in a monospaced face; names users give read as text.
enum SessionNameStyle {
    static func font(_ row: SessionRowModel, mono: Font, text: Font) -> Font {
        row.title == nil ? mono : text
    }

    /// A tmux name keeps its id end when cut; a name a user gave keeps its start.
    static func truncation(_ row: SessionRowModel) -> Text.TruncationMode {
        row.title == nil ? .middle : .tail
    }
}

/// The open session's name being edited in its header: Return saves, Escape cancels, and
/// clicking away saves too. Empty clears the name (the tmux name shows again).
struct SessionRenameField: View {
    @Bindable var model: AppModel
    let session: SessionRowModel

    static let width: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            NameField(text: model.renameDraft, placeholder: session.handle, isActive: true, actions: actions)
                .frame(width: Self.width, height: 20)
                .padding(.horizontal, Metrics.sm)
                .padding(.vertical, Metrics.xxs)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                        .strokeBorder(model.renameError == nil ? Palette.accent.opacity(0.7) : Palette.danger, lineWidth: 1)
                )
                .help("Name this session: Return saves, Escape cancels; empty shows its tmux name again")
            if let error = model.renameError {
                Text(verbatim: error)
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.danger)
                    .lineLimit(1)
            }
        }
    }

    var actions: NameFieldActions {
        NameFieldActions(
            onChange: change, onSubmit: model.commitRename, onCancel: model.cancelRename, onStep: nil, onFocus: focus)
    }

    func change(_ text: String) {
        model.renameDraft = text
    }

    /// Clicking away saves, as Return does; after Return or Escape nothing is left to save.
    func focus(_ focused: Bool) {
        model.setEditing(.sessionName, focused)
        if !focused, model.renamingSessionId == session.id {
            model.commitRename()
        }
    }
}
