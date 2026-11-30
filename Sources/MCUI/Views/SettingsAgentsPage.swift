import MCProtocol
import SwiftUI

/// Settings → Agents: each agent on the host (installed, version, sign-in and its expiry,
/// updates) with Sign in and Update, and what New session starts with: the default agent,
/// and each agent's default model and effort. Works from any Mac connected to the host.
struct AgentSettingsPage: View {
    let model: AppModel

    var body: some View {
        let rows = model.agentSettingsRows()
        VStack(alignment: .leading, spacing: Metrics.xl) {
            SettingsHeader(
                title: "Agents",
                subtitle: "The coding agents on the host: sign-in, updates, and what new sessions start with.")
            if rows.isEmpty {
                SettingsCard(title: "Agents") {
                    HStack(spacing: Metrics.md) {
                        SettingsNote(symbol: "hourglass", text: "Waiting for the host to list its agents.")
                        Spacer(minLength: Metrics.md)
                        Button(action: model.refreshAgents) {
                            PillLabel(title: "Refresh", symbol: "arrow.clockwise", key: nil)
                        }
                        .buttonStyle(PillStyle(kind: .outline))
                        .fixedSize()
                    }
                }
            } else {
                SettingsCard(title: "New sessions") {
                    SettingsRow(title: "Default agent", detail: "Preselected in New session when both are installed.") {
                        DefaultAgentPicker(model: model, agents: rows.filter(\.isUsable).map(\.agent))
                    }
                }
                ForEach(rows) { row in
                    AgentSettingsCard(model: model, row: row)
                }
            }
        }
    }
}

/// "Host default", then each usable agent.
struct DefaultAgentPicker: View {
    let model: AppModel
    let agents: [AgentKind]

    var body: some View {
        HStack(spacing: Metrics.xxs) {
            DefaultAgentSegment(model: model, agent: nil)
            ForEach(agents, id: \.self) { agent in
                DefaultAgentSegment(model: model, agent: agent)
            }
        }
        .padding(3)
        .background(Palette.well, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
    }
}

struct DefaultAgentSegment: View {
    let model: AppModel
    /// nil: the host's default.
    let agent: AgentKind?

    var body: some View {
        OptionChip(
            title: agent.map { AgentBadge.style(for: $0).label } ?? "Host default", symbol: nil,
            isSelected: model.defaultAgentSetting == agent, action: select)
    }

    func select() {
        model.setDefaultAgent(agent)
    }
}

/// One agent: its state, Sign in and Update, and its defaults for new sessions.
struct AgentSettingsCard: View {
    let model: AppModel
    let row: AgentSettingsRow

    var body: some View {
        let style = AgentBadge.style(for: row.agent)
        SettingsCard(title: style.label) {
            HStack(alignment: .top, spacing: Metrics.lg) {
                VStack(alignment: .leading, spacing: Metrics.xs) {
                    AgentFact(symbol: "shippingbox", text: row.installation, color: Palette.textPrimary)
                    AgentFact(
                        symbol: row.isSignedOut ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle",
                        text: row.signIn, color: row.isSignedOut ? Palette.danger : Palette.textSecondary)
                    if let update = row.update {
                        AgentFact(symbol: "arrow.down.circle", text: update, color: Palette.accent)
                    }
                    if let status = model.updateStatus(of: row.agent) {
                        AgentFact(symbol: "arrow.triangle.2.circlepath", text: status, color: Palette.textSecondary)
                    }
                    ForEach(Self.notes(for: row.agent), id: \.self) { note in
                        AgentFact(symbol: "info.circle", text: note, color: Palette.textSecondary)
                    }
                }
                Spacer(minLength: Metrics.md)
                actions
            }
            if row.isUsable {
                OptionLine(
                    title: "Model", choices: row.models.map { ($0.id, $0.label) },
                    selected: model.agentDefaults[row.agent]?.model, onChoose: chooseModel)
                OptionLine(
                    title: "Effort", choices: model.defaultEfforts(for: row.agent).map { ($0, $0.capitalized) },
                    selected: model.agentDefaults[row.agent]?.effort, onChoose: chooseEffort)
            }
            mcpLine
        }
    }

    private var actions: some View {
        HStack(spacing: Metrics.sm) {
            Button(action: signIn) {
                PillLabel(title: "Sign in…", symbol: "person.badge.key", key: nil)
            }
            .buttonStyle(PillStyle(kind: row.isSignedOut ? .deny : .outline))
            .fixedSize()
            .disabled(!row.isUsable)
            Button(action: update) {
                PillLabel(title: "Update", symbol: "arrow.down.circle", key: nil)
            }
            .buttonStyle(PillStyle(kind: row.update == nil ? .quiet : .primary))
            .fixedSize()
            .disabled(!row.canUpdate || model.agents.updates[row.agent]?.phase == .started)
            .help(row.agent == .claude
                ? "Claude updates itself; this restarts idle sessions on the new build."
                : "Updates Codex on the host, then resumes its idle sessions.")
        }
    }

    /// The user's own MCP servers for this agent, on a line of its own.
    private var mcpLine: some View {
        HStack(spacing: Metrics.md) {
            AgentFact(symbol: "server.rack", text: Self.mcpText, color: Palette.textSecondary)
            Spacer(minLength: Metrics.md)
            Button(action: mcpServers) {
                PillLabel(title: "MCP servers…", symbol: nil, key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(!row.isUsable || model.mcpServersUnavailable != nil)
            .help(model.mcpServersUnavailable ?? Self.mcpText)
        }
    }

    static let mcpText = "Your own MCP servers, which every project's sessions get"

    func mcpServers() {
        model.openMcpServers(projectPath: nil, agent: row.agent)
    }

    /// The Codex minor Octopod drives (the host's `CodexVersionGate.supported`).
    static let supportedCodex = "0.172"

    /// What the user should know about driving the agent: for Codex, the one version
    /// Octopod supports, and that folder trust is the user's to give, in a terminal.
    static func notes(for agent: AgentKind) -> [String] {
        guard agent == .codex else { return [] }
        return [
            "Octopod supports Codex \(supportedCodex).x; another version opens in a terminal only",
            "Trust questions are answered in a terminal",
        ]
    }

    func signIn() {
        model.beginLogin(row.agent, from: .settings)
    }

    func update() {
        model.updateAgent(row.agent)
    }

    func chooseModel(_ id: String?) {
        model.setDefaultModel(id, for: row.agent)
    }

    func chooseEffort(_ effort: String?) {
        model.setDefaultEffort(effort, for: row.agent)
    }
}

/// A line of an agent's state.
struct AgentFact: View {
    let symbol: String
    let text: String
    let color: Color

    var body: some View {
        Label {
            Text(verbatim: text)
        } icon: {
            Image(systemName: symbol).frame(width: 16)
        }
        .font(Typography.secondary.weight(.medium))
        .foregroundStyle(color)
    }
}
