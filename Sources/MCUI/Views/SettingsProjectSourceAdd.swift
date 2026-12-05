import MCProtocol
import SwiftUI

/// Adding a project source or a project (P1: from inside a source): a path on the Studio,
/// completed from the Studio's folder names (names only), its kind and depth, and the
/// Studio's own preview of what it would add. On the Studio its folder picker fills the
/// path too.
struct ProjectSourceAddPanel: View {
    @Bindable var model: AppModel
    let host: HostSettings?
    @State private var picking = false

    private var sources: ProjectSourcesModel { model.projectSources }

    var body: some View {
        @Bindable var sources = sources
        VStack(alignment: .leading, spacing: Metrics.md) {
            SectionLabel(title: "Path on the Studio")
            HStack(spacing: Metrics.sm) {
                ProjectSourcePathField(model: model)
                if host != nil {
                    Button(action: pick) {
                        PillLabel(title: "Choose…", symbol: "folder", key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .outline))
                    .fixedSize()
                }
            }
            ProjectSourceSuggestions(sources: sources)
            ProjectSourceKindPicker(sources: sources)
            previewLine
            if sources.currentPreview?.needsConfirmation == true {
                SettingsRow(
                    title: "Use my whole home folder",
                    detail: "The repositories and other folders directly in your home folder are suggested, except its standard folders such as Documents."
                ) {
                    SettingsSwitch(isOn: $sources.confirmsHome)
                }
            }
            if let error = sources.submitError {
                SettingsNote(symbol: "exclamationmark.triangle.fill", text: error, color: Palette.danger)
            }
            buttons
        }
        .padding(Metrics.md)
        .background(Palette.well.opacity(0.5), in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous).strokeBorder(Palette.stroke, lineWidth: 1))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], onCompletion: picked)
    }

    private var previewLine: some View {
        let line = Self.previewLine(sources.currentPreview, path: sources.path)
        return SettingsNote(symbol: line.symbol, text: line.text, color: line.color)
    }

    private var buttons: some View {
        HStack(spacing: Metrics.sm) {
            Spacer()
            Button(action: sources.cancelAdding) {
                PillLabel(title: "Cancel", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .fixedSize()
            Button(action: model.addProjectSource) {
                PillLabel(title: Self.addTitle(sources), symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(!sources.canSubmit)
        }
    }

    func pick() {
        picking = true
    }

    func picked(_ result: Result<URL, any Error>) {
        guard let path = host?.pickedPath(result) else { return }
        sources.draftPath = path
    }

    /// "Adding…", "Add Project" or "Add Source".
    static func addTitle(_ sources: ProjectSourcesModel) -> String {
        if sources.isSubmitting { return "Adding…" }
        return sources.currentPreview?.kind == .project ? "Add Project" : "Add Source"
    }

    /// What the preview says about the path as typed.
    static func previewLine(_ preview: ProjectSourcePreview?, path: String) -> (symbol: String, text: String, color: Color) {
        guard !path.isEmpty else { return ("text.cursor", "Type a folder on the Studio.", Palette.textTertiary) }
        guard let preview else { return ("hourglass", "Checking on the Studio…", Palette.textTertiary) }
        if let refusal = preview.refusal { return ("xmark.octagon.fill", refusal, Palette.danger) }
        if preview.kind == .project {
            return ("checkmark.circle.fill", "This would add the project \(preview.sampleNames.first ?? path).", Palette.success)
        }
        guard preview.projectCount > 0 else {
            return ("exclamationmark.triangle.fill", "No projects there yet: nothing to suggest.", Palette.warning)
        }
        let names = preview.sampleNames.joined(separator: ", ")
        let more = preview.projectCount > preview.sampleNames.count ? ", …" : ""
        return ("checkmark.circle.fill", "This would suggest \(projects(preview.projectCount)): \(names)\(more)", Palette.success)
    }

    static func projects(_ count: Int) -> String {
        count == 1 ? "1 project" : "\(count) projects"
    }
}

/// The Studio's folder names that complete the path.
struct ProjectSourceSuggestions: View {
    let sources: ProjectSourcesModel

    var body: some View {
        let names = sources.suggestions
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(names, id: \.self) { name in
                    ProjectSourceSuggestion(sources: sources, name: name)
                }
            }
            .padding(.vertical, Metrics.xxs)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        }
    }
}

/// One completion: picking it continues the path inside that folder.
struct ProjectSourceSuggestion: View {
    let sources: ProjectSourcesModel
    let name: String

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
                Text(verbatim: name)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func choose() {
        sources.choose(name)
    }
}

/// The path field. Joins `isTextInputFocused` while it has the keyboard; Return adds.
struct ProjectSourcePathField: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var sources = model.projectSources
        SetupField(placeholder: "~/code", text: $sources.draftPath, mono: true)
            .focused($focused)
            .onSubmit(submit)
            .onChange(of: focused, reportFocus)
            .onChange(of: sources.focusToken, initial: true, focus)
            .onDisappear(perform: endEditing)
    }

    func submit() {
        model.addProjectSource()
    }

    func reportFocus() {
        model.setEditing(.projectSourcePath, focused)
    }

    func focus() {
        focused = true
    }

    func endEditing() {
        model.setEditing(.projectSourcePath, false)
    }
}

/// Detect, a folder of projects (one or two levels deep) or one project.
struct ProjectSourceKindPicker: View {
    @Bindable var sources: ProjectSourcesModel

    static let kinds: [(ProjectSourceKind?, String)] = [
        (nil, "Detect"), (.folder, "Folder of projects"), (.project, "Project"),
    ]

    /// The levels show unless Project is picked: under Detect too, whatever it detects, so
    /// a folder taken for one project can still be made a folder of projects (PRJ1).
    static func showsDepths(_ draftKind: ProjectSourceKind?) -> Bool {
        draftKind != .project
    }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            ForEach(Self.kinds, id: \.1) { kind, title in
                ProjectSourceChip(title: title, isOn: sources.draftKind == kind, sources: sources, choice: .kind(kind))
            }
            Spacer(minLength: Metrics.md)
            if Self.showsDepths(sources.draftKind) {
                ForEach(Array(ProjectSourceLimits.depths), id: \.self) { depth in
                    ProjectSourceChip(
                        title: depth == 1 ? "1 level" : "\(depth) levels", isOn: sources.draftDepth == depth,
                        sources: sources, choice: .depth(depth))
                }
            }
        }
    }
}

/// One kind or depth choice.
struct ProjectSourceChip: View {
    enum Choice {
        case kind(ProjectSourceKind?)
        case depth(Int)
    }

    let title: String
    let isOn: Bool
    let sources: ProjectSourcesModel
    let choice: Choice

    var body: some View {
        Button(action: select) {
            Text(verbatim: title)
                .font(Typography.small.weight(isOn ? .semibold : .regular))
                .foregroundStyle(isOn ? Palette.accent : Palette.textSecondary)
                .padding(.horizontal, Metrics.md)
                .frame(height: 26)
                .background(isOn ? Palette.accentSoft : Palette.neutralSoft, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    func select() {
        switch choice {
        case .kind(let kind): sources.draftKind = kind
        case .depth(let depth): sources.draftDepth = depth
        }
    }
}
