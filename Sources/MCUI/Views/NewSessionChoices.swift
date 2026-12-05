import MCProtocol
import SwiftUI

/// "New conversation" or "Resume a conversation", at the top of the New session panel.
struct NewSessionModeSwitch: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: Metrics.xxs) {
            ForEach(NewSessionMode.allCases, id: \.self) { mode in
                NewSessionModeSegment(model: model, mode: mode)
            }
        }
        .padding(3)
        .background(Palette.well, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

/// One of the two modes.
struct NewSessionModeSegment: View {
    let model: AppModel
    let mode: NewSessionMode

    var body: some View {
        OptionChip(title: mode.title, symbol: mode.symbol, isSelected: model.newSessionMode == mode, action: select)
    }

    func select() {
        model.setNewSessionMode(mode)
    }
}

/// The agent step: one segment per usable agent, in its colour (Claude violet, Codex teal),
/// with its version underneath.
struct NewSessionAgentPicker: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: Metrics.sm) {
            ForEach(Array(model.newSessionAgents.enumerated()), id: \.element) { index, agent in
                AgentChoice(
                    agent: agent, index: index + 1, version: model.agents.status(of: agent)?.version,
                    isSelected: agent == model.newSessionAgent, onChoose: model.chooseAgent)
            }
        }
    }
}

/// One agent in the agent step.
struct AgentChoice: View {
    let agent: AgentKind
    let index: Int
    let version: String?
    let isSelected: Bool
    let onChoose: (AgentKind) -> Void

    var body: some View {
        let style = AgentBadge.style(for: agent)
        let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
        Button(action: choose) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: style.symbol)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(style.tone.foreground)
                    .frame(width: 26, height: 26)
                    .background(style.tone.background, in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: style.label)
                        .font(Typography.bodyEmphasis)
                        .foregroundStyle(Palette.textPrimary)
                    Text(verbatim: version.map { "v" + CardText.plain($0, maxLength: AgentStore.Limits.version) } ?? "installed")
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
                Spacer(minLength: Metrics.sm)
                KeyCap(label: String(index))
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .background(isSelected ? style.tone.background : .clear, in: shape)
            .overlay(shape.strokeBorder(isSelected ? style.tone.foreground.opacity(0.6) : Palette.stroke, lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(style.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func choose() {
        onChoose(agent)
    }
}

/// The collapsed "Options" row under the steps: model and effort for this session only
/// (defaults from Settings → Agents). Off the Return path: only a click opens it. Further
/// per-session options (a worktree) join it as more rows.
struct NewSessionOptionsRow: View {
    let model: AppModel

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            Button(action: model.toggleNewSessionOptions) {
                HStack(spacing: Metrics.sm) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                    Text("OPTIONS")
                        .font(Typography.section)
                        .tracking(Typography.sectionTracking)
                        .foregroundStyle(Palette.textTertiary)
                    Spacer(minLength: Metrics.sm)
                    Text(verbatim: model.newSessionOptionsSummary)
                        .font(Typography.secondary.weight(.semibold))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                    Image(systemName: model.isNewSessionOptionsOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Options: " + model.newSessionOptionsSummary)
            if model.isNewSessionOptionsOpen {
                OptionLine(
                    title: "Model", choices: model.agents.models(of: model.newSessionAgent).map { ($0.id, $0.label) },
                    selected: model.newSessionModel, onChoose: model.chooseNewSessionModel)
                OptionLine(
                    title: "Effort", choices: model.newSessionEfforts.map { ($0, $0.capitalized) },
                    selected: model.newSessionEffort, onChoose: model.chooseNewSessionEffort)
                // A worktree needs git: a project folder without it has no such option.
                if model.newSessionProjectPath.map(model.isGitProject) != false {
                    WorktreeOptionRow(git: model.git)
                }
            }
        }
        .padding(Metrics.md)
        .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

/// "Model  [Default] [Opus 5.5] [Sonnet 5.5]": a label and a row of choices, the first
/// going back to the default.
struct OptionLine: View {
    let title: String
    let choices: [(id: String, label: String)]
    let selected: String?
    let onChoose: (String?) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
            Text(verbatim: title)
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.textSecondary)
                .frame(width: 52, alignment: .leading)
            ScrollView(.horizontal) {
                HStack(spacing: Metrics.xs) {
                    OptionValueChip(title: "Default", value: nil, selected: selected, onChoose: onChoose)
                    ForEach(choices, id: \.id) { choice in
                        OptionValueChip(
                            title: CardText.plain(choice.label, maxLength: AgentStore.Limits.label), value: choice.id,
                            selected: selected, onChoose: onChoose)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }
}

/// One choice of an option line; `nil` is the default.
struct OptionValueChip: View {
    let title: String
    let value: String?
    let selected: String?
    let onChoose: (String?) -> Void

    var body: some View {
        OptionChip(title: title, symbol: nil, isSelected: value == selected, action: choose)
    }

    func choose() {
        onChoose(value)
    }
}

/// A small selectable capsule (accent when selected).

struct OptionChip: View {
    let title: String
    let symbol: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.xs) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                }
                Text(verbatim: title)
            }
            .font(Typography.secondary.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Palette.accent : Palette.textSecondary)
            .padding(.horizontal, Metrics.sm + 2)
            .frame(height: 24)
            .background(isSelected ? Palette.accentSoft : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1))
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The resume step: the project's saved conversations, newest first (first prompt, age,
/// agent). Return or a click resumes the highlighted one.
struct ResumeList: View {
    let model: AppModel

    var body: some View {
        let items = model.newSessionConversations
        if items.isEmpty {
            Text(verbatim: model.isLoadingConversations ? "Loading conversations from the host…" : "No saved conversations in this project.")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textTertiary)
                .frame(height: 36)
        } else {
            let highlighted = model.newSessionConversation?.id
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: Metrics.xxs) {
                        ForEach(items) { item in
                            ConversationChoice(
                                item: item, now: model.now, isSelected: item.id == highlighted,
                                onChoose: model.chooseConversation)
                        }
                    }
                }
                .frame(maxHeight: 220)
                .modifier(KeepsHighlightVisible(proxy: proxy, id: highlighted))
            }
        }
    }
}

/// One saved conversation in the resume list.
struct ConversationChoice: View {
    let item: ConversationSummary
    let now: Date
    let isSelected: Bool
    let onChoose: (String) -> Void

    static let untitled = "(no prompt)"

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
        Button(action: choose) {
            HStack(spacing: Metrics.sm + 2) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Palette.accent : Palette.textTertiary)
                Text(verbatim: Self.title(item))
                    .font(Typography.body)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Metrics.sm)
                AgentBadge(agent: item.agent)
                Text(verbatim: Age.format(from: item.modifiedAt, to: now))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .frame(minWidth: 28, alignment: .trailing)
                if isSelected {
                    KeyCap(label: "↩")
                }
            }
            .padding(.horizontal, Metrics.md)
            .frame(height: 34)
            .background(isSelected ? Palette.accentSoft : .clear, in: shape)
            .overlay(shape.strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(item.id)
    }

    static func title(_ item: ConversationSummary) -> String {
        let prompt = item.firstPrompt.map { CardText.plain($0, maxLength: AgentStore.Limits.prompt) } ?? ""
        return prompt.isEmpty ? untitled : prompt
    }

    func choose() {
        onChoose(item.id)
    }
}
