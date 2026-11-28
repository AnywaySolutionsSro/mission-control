import MCProtocol
import SwiftUI

/// The New session panel: pick a project, optionally give a first prompt, and choose how
/// the session asks for permission.
///
/// Drawn as an in-window overlay rather than a system sheet so it shares the
/// window's glass and can be snapshot-tested.
struct NewSessionSheet: View {
    @Bindable var model: AppModel
    @FocusState private var promptFocused: Bool

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture(perform: model.cancelNewSession)
            VStack(alignment: .leading, spacing: Metrics.lg) {
                Text("New session")
                    .font(Typography.headline)
                    .foregroundStyle(Palette.textPrimary)
                SectionLabel(title: "Project")
                projectList
                SectionLabel(title: "First prompt")
                TextField("What should Claude work on?", text: $model.newSessionPrompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Typography.body)
                    .lineLimit(3...6)
                    .focused($promptFocused)
                    .onChange(of: promptFocused, reportFocus)
                    .onDisappear(perform: endEditing)
                    .padding(Metrics.md)
                    .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                            .strokeBorder(Palette.stroke, lineWidth: 1)
                    )
                SectionLabel(title: "Permissions")
                PermissionModePicker(model: model)
                buttons
            }
            .padding(Metrics.xl + 4)
            .frame(width: Metrics.sheetWidth)
            .background(Palette.surface.opacity(0.6), in: panel)
            .mcGlass(in: panel)
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
        }
        .onAppear(perform: focusPrompt)
    }

    @ViewBuilder private var projectList: some View {
        if model.projects.isEmpty {
            Text("Loading projects from the host…")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textTertiary)
                .frame(height: 36)
        } else {
            ScrollView {
                LazyVStack(spacing: Metrics.xxs) {
                    ForEach(model.projectChoices) { project in
                        ProjectChoice(
                            model: model,
                            project: project,
                            isSelected: project.id == model.newSessionProjectPath
                        )
                    }
                }
            }
            .frame(maxHeight: 180)
        }
    }

    private var buttons: some View {
        HStack(spacing: Metrics.sm + 2) {
            Spacer()
            Button(action: model.cancelNewSession) { PillLabel(title: "Cancel", symbol: nil, key: "esc") }
                .buttonStyle(PillStyle(kind: .quiet))
            Button(action: model.submitNewSession) { PillLabel(title: "Start session", symbol: "play.fill", key: "⌘↩") }
                .buttonStyle(PillStyle(kind: .primary))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.newSessionProjectPath == nil)
        }
    }

    func focusPrompt() {
        promptFocused = true
    }

    func reportFocus() {
        model.setEditing(.newSessionPrompt, promptFocused)
    }

    func endEditing() {
        model.setEditing(.newSessionPrompt, false)
    }
}

/// A selectable project row in the New session panel.
struct ProjectChoice: View {
    let model: AppModel
    let project: ProjectChoiceModel
    let isSelected: Bool

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Metrics.sm + 2) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Palette.accent : Palette.textTertiary)
                Text(verbatim: project.name)
                    .font(Typography.bodyEmphasis)
                    .foregroundStyle(Palette.textPrimary)
                Spacer()
                Text(verbatim: project.path)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .truncationMode(.head)
            }
            .lineLimit(1)
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func choose() {
        model.newSessionProjectPath = project.id
    }
}
