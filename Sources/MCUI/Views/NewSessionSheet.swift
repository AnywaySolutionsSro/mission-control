import MCProtocol
import SwiftUI

/// The New session panel, driven from the keyboard one step at a time: pick a project,
/// then how the session asks for permission, then an optional name, then write a first
/// prompt. Return confirms a step and moves to the next; Return in the prompt starts the
/// session. Resuming asks for the permission mode too, before the conversation.
///
/// Drawn as an in-window overlay rather than a system sheet so it shares the
/// window's flat layers and can be snapshot-tested. Its keys reach the model through the
/// window's key handler (`AppModel.handleNewSessionKey`), except in the prompt, whose
/// editor handles its own (`PromptEditor`).
struct NewSessionSheet: View {
    @Bindable var model: AppModel

    private var panel: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture(perform: model.cancelNewSession)
            VStack(alignment: .leading, spacing: Metrics.md) {
                HStack(spacing: Metrics.md) {
                    Text("New session")
                        .font(Typography.headline)
                        .foregroundStyle(Palette.textPrimary)
                    Spacer(minLength: Metrics.sm)
                    NewSessionModeSwitch(model: model)
                }
                ForEach(model.newSessionSteps, id: \.self) { step in
                    NewSessionStepSection(model: model, step: step, summary: summary(for: step)) {
                        content(for: step)
                    }
                }
                if model.newSessionMode == .start {
                    NewSessionOptionsRow(model: model)
                }
                if let failure = model.newSessionStartFailure {
                    NewSessionStartFailure(text: failure)
                }
                buttons
            }
            .padding(Metrics.xl + 4)
            .background(NewSessionKeyCatcher(model: model, step: model.newSessionStep))
            .frame(width: Metrics.sheetWidth)
            .flatLayer(panel, fill: Layers.sheet, stroke: Palette.strokeStrong)
            .shadow(color: .black.opacity(0.35), radius: 30, y: 12)
        }
        .onDisappear(perform: endEditing)
    }

    private var projectSummary: String? {
        model.projectChoices.first { $0.id == model.newSessionProjectPath }?.name
    }

    func summary(for step: NewSessionStep) -> String? {
        switch step {
        case .project: projectSummary
        case .agent: AgentBadge.style(for: model.newSessionAgent).label
        case .permissions: PermissionModeStyle.of(model.newSessionPermissionMode).title
        case .name: model.newSessionName.isEmpty ? nil : model.newSessionName
        case .prompt, .conversation: nil
        }
    }

    @ViewBuilder private func content(for step: NewSessionStep) -> some View {
        switch step {
        case .project:
            if model.newSessionStep == .project {
                projectList
            }
        case .agent: NewSessionAgentPicker(model: model)
        case .permissions:
            VStack(alignment: .leading, spacing: Metrics.sm) {
                PermissionModePicker(model: model)
                if let block = model.newSessionBypassBlock {
                    NewSessionTrustNote(model: model, block: block)
                }
            }
            // Codex's trust of the folder is asked for once the agent and the folder are picked.
            .task(id: model.newSessionTrustPath) { model.ensureFolderTrust() }
        case .name:
            // Optional: a header line (with the name, once typed) until Tab or a click reaches it.
            if model.newSessionStep == .name {
                NewSessionNameField(model: model)
            }
        case .prompt: promptField
        case .conversation: ResumeList(model: model)
        }
    }

    @ViewBuilder private var projectList: some View {
        if model.projects.isEmpty {
            HStack(spacing: Metrics.md) {
                Text(model.hasProjectList ? "No projects yet: add a folder of projects, or one project." : "Loading projects from the host…")
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textTertiary)
                Spacer(minLength: Metrics.sm)
                if model.hasProjectList {
                    AddProjectSourceButton(model: model, style: .text)
                }
            }
            .frame(height: 36)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Metrics.xxs) {
                        ForEach(model.projectChoices) { project in
                            ProjectChoice(
                                model: model,
                                project: project,
                                isSelected: project.id == model.newSessionProjectPath
                            )
                        }
                        // The list's footer, inside it: it never squeezes the list.
                        AddProjectSourceButton(model: model, style: .text)
                            .padding(.leading, Metrics.md)
                            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    }
                }
                .frame(maxHeight: 180)
                .modifier(KeepsHighlightVisible(proxy: proxy, id: model.newSessionProjectPath))
            }
        }
    }

    private var promptField: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            PromptEditor(model: model, isActive: model.newSessionStep == .prompt)
                .frame(height: 54)
                .overlay(alignment: .topLeading) { placeholder }
                .padding(Metrics.md)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                        .strokeBorder(model.newSessionError == nil ? Palette.stroke : Palette.danger, lineWidth: 1)
                )
            if let error = model.newSessionError {
                Label {
                    Text(verbatim: error)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.danger)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if model.newSessionPrompt.isEmpty {
            Text(verbatim: "What should \(AgentBadge.style(for: model.newSessionAgent).label) work on? (optional)")
                .font(Typography.body)
                .foregroundStyle(Palette.textTertiary)
                .allowsHitTesting(false)
        }
    }

    private var buttons: some View {
        HStack(spacing: Metrics.sm + 2) {
            Text("⇥ ⇧⇥ steps")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: Metrics.sm)
            Button(action: model.cancelNewSession) { PillLabel(title: "Cancel", symbol: nil, key: "esc") }
                .buttonStyle(PillStyle(kind: .quiet))
            Button(action: model.submitNewSession) { submitLabel }
                .buttonStyle(PillStyle(kind: .primary))
                .fixedSize()
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSubmit)
        }
    }

    @ViewBuilder private var submitLabel: some View {
        if model.newSessionStarting {
            PillLabel(title: model.newSessionMode == .resume ? "Resuming…" : "Starting…", symbol: "hourglass", key: nil)
        } else if model.newSessionMode == .resume {
            PillLabel(title: "Resume", symbol: "clock.arrow.circlepath", key: "⌘↩")
        } else {
            PillLabel(title: "Start session", symbol: "play.fill", key: "⌘↩")
        }
    }

    private var canSubmit: Bool {
        model.newSessionProjectPath != nil && !model.newSessionStarting && model.newSessionBypassBlock == nil
            && (model.newSessionMode == .start || !model.newSessionConversations.isEmpty)
    }

    func endEditing() {
        model.setEditing(.newSessionPrompt, false)
        model.setEditing(.newSessionName, false)
    }
}

/// Why the host did not start the session, in its words, above the buttons. The panel keeps
/// what was typed and chosen, so the start can be changed and sent again.
struct NewSessionStartFailure: View {
    let text: String

    var body: some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: "exclamationmark.octagon.fill")
        }
        .font(Typography.secondary.weight(.semibold))
        .foregroundStyle(Palette.danger)
        .fixedSize(horizontal: false, vertical: true)
        .padding(Metrics.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.dangerSoft, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
    }
}

/// Where a step stands relative to the panel's current one.
enum NewSessionStepState: Equatable {
    case done, current, upcoming

    init(_ step: NewSessionStep, current: NewSessionStep, steps: [NewSessionStep] = NewSessionMode.start.steps(showsAgent: false)) {
        let index = Self.position(of: step, in: steps)
        let currentIndex = Self.position(of: current, in: steps)
        self = step == current ? .current : (index < currentIndex ? .done : .upcoming)
    }

    /// The step's place in the walk, from 0 (0 too for a step the walk does not show).
    static func position(of step: NewSessionStep, in steps: [NewSessionStep]) -> Int {
        steps.firstIndex(of: step) ?? 0
    }
}

/// One step of the New session panel: a numbered header (accent while it is the step the
/// keyboard is in, with that step's keys; a check and the choice once it is done) over
/// its content. Clicking the header goes to the step.
struct NewSessionStepSection<Content: View>: View {
    let model: AppModel
    let step: NewSessionStep
    let summary: String?
    @ViewBuilder let content: Content

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    }

    var body: some View {
        let steps = model.newSessionSteps
        let state = NewSessionStepState(step, current: model.newSessionStep, steps: steps)
        let isCurrent = state == .current
        VStack(alignment: .leading, spacing: Metrics.sm) {
            Button(action: select) {
                HStack(spacing: Metrics.sm) {
                    StepBadge(number: NewSessionStepState.position(of: step, in: steps) + 1, state: state)

                    Text(verbatim: step.title.uppercased())
                        .font(Typography.section)
                        .tracking(Typography.sectionTracking)
                        .foregroundStyle(isCurrent ? Palette.accent : Palette.textTertiary)
                    Spacer(minLength: Metrics.sm)
                    trailing(state)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            content
        }
        .padding(Metrics.md)
        .background(isCurrent ? Palette.accentSoft : Color.clear, in: shape)
        .overlay(shape.strokeBorder(isCurrent ? Palette.accent.opacity(0.7) : Palette.stroke, lineWidth: isCurrent ? 1.5 : 1))
        .opacity(state == .upcoming ? 0.6 : 1)
    }

    @ViewBuilder private func trailing(_ state: NewSessionStepState) -> some View {
        if state == .current {
            Text(verbatim: step.keyHint)
                .font(Typography.small)
                .foregroundStyle(Palette.textSecondary)
        } else if let summary {
            Text(verbatim: summary)
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    func select() {
        model.goToNewSessionStep(step)
    }
}

/// The step's number in a circle: filled accent while current, a check once done.
struct StepBadge: View {
    let number: Int
    let state: NewSessionStepState

    var body: some View {
        ZStack {
            Circle()
                .fill(state == .current ? Palette.accent : Palette.neutralSoft)
            if state == .done {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Palette.success)
            } else {
                Text(verbatim: String(number))
                    .font(Typography.railBadge)
                    .foregroundStyle(state == .current ? Palette.primaryText : Palette.textSecondary)
            }
        }
        .frame(width: 18, height: 18)
    }
}

/// Scrolls the project list so the highlighted project stays in view as the keys move it.
struct KeepsHighlightVisible: ViewModifier {
    let proxy: ScrollViewProxy
    let id: String?

    func body(content: Content) -> some View {
        content.onChange(of: id, initial: true, scroll)
    }

    func scroll() {
        proxy.scrollTo(id)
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
                if !project.hasGit {
                    NoGitTag()
                }
                Spacer()
                Text(verbatim: project.path)
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .truncationMode(.head)
                if isSelected {
                    KeyCap(label: "↩")
                }
            }
            .lineLimit(1)
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
            .background(
                isSelected ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                    .strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(project.id)
    }

    func choose() {
        model.chooseProject(project.id)
    }
}
