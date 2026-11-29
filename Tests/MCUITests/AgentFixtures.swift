import Foundation
import MCProtocol
@testable import MCUI

/// Agents, models and lifecycle states for the L2 tests.
enum AgentFixtures {
    static let claudeModels = [
        AgentModelOption(id: "opus", label: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high"),
        AgentModelOption(id: "sonnet", label: "Sonnet 5.5", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
        AgentModelOption(id: "haiku", label: "Haiku 5", efforts: [], defaultEffort: nil),
    ]

    static let codexModels = [
        AgentModelOption(id: "gpt-6.2-sol", label: "GPT-6.2 Sol", efforts: ["minimal", "low", "medium", "high"], defaultEffort: "medium"),
        AgentModelOption(id: "gpt-6.2-codex", label: "GPT-6.2 Codex", efforts: ["low", "medium", "high"], defaultEffort: "medium"),
    ]

    static func claude(
        installed: Bool = true, usable: Bool = true, loggedIn: Bool? = true, expires: Date? = nil,
        isDefault: Bool = true
    ) -> AgentStatus {
        AgentStatus(
            agent: .claude, installed: installed, usable: usable, path: "/opt/homebrew/bin/claude", version: "2.1.4",
            loggedIn: loggedIn, loginExpiresAt: expires, updateAvailable: nil, latestVersion: nil,
            models: usable ? claudeModels : [], defaultModel: "opus", defaultEffort: "high", isDefault: isDefault)
    }

    static func codex(
        installed: Bool = true, usable: Bool = true, loggedIn: Bool? = true, update: Bool? = false,
        latest: String? = nil, isDefault: Bool = false
    ) -> AgentStatus {
        AgentStatus(
            agent: .codex, installed: installed, usable: usable, path: installed ? "/opt/homebrew/bin/codex" : nil,
            version: installed ? "0.98.0" : nil, loggedIn: loggedIn, loginExpiresAt: nil, updateAvailable: update,
            latestVersion: latest, models: usable ? codexModels : [], defaultModel: nil, defaultEffort: nil,
            isDefault: isDefault)
    }

    /// Both agents usable, Codex listed first (the store sorts Claude first).
    static let both: [AgentStatus] = [codex(), claude()]

    static func lifecycle(
        _ id: String, needsLogin: Bool = false, model: String? = "opus", effort: String? = "high",
        restart: Bool = false, busy: Bool = false
    ) -> SessionLifecycleState {
        SessionLifecycleState(
            sessionId: id, needsLogin: needsLogin, model: model, effort: effort, restartAvailable: restart, busy: busy)
    }

    static let conversations: [ConversationSummary] = [
        ConversationSummary(
            id: "0b6c1f7e-1111-4c1e-9a55-000000000001", agent: .claude, firstPrompt: "Add dark mode to the gallery",
            modifiedAt: Fixtures.ago(7_200)),
        ConversationSummary(
            id: "0b6c1f7e-1111-4c1e-9a55-000000000002", agent: .codex, firstPrompt: "Speed up the image pipeline",
            modifiedAt: Fixtures.ago(300)),
        ConversationSummary(
            id: "0b6c1f7e-1111-4c1e-9a55-000000000003", agent: .claude, firstPrompt: nil,
            modifiedAt: Fixtures.ago(200_000)),
    ]

    static let claudeLink = "https://claude.ai/oauth/authorize?code=true&client_id=abc&state=xyz"
    static let codexLink = "https://auth.openai.com/codex/device"
    /// Codex's ChatGPT sign-in page, whose callback waits on the Studio's port 1455.
    static let codexPage = "https://auth.openai.com/oauth/authorize?state=abc&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback"

    /// A model with sessions and projects, the inventory and (optionally) lifecycle states.
    @MainActor
    static func model(
        inventory: [AgentStatus] = both, states: [SessionLifecycleState] = [], sent: SentMessages? = nil,
        defaults: SessionDefaults? = nil, ports: PortsModel = PortsModel(opener: RecordingOpener())
    ) -> AppModel {
        // Opens nothing: a test never reaches a browser.
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: ports)
        if let sent {
            model.onSend = { sent.record($0) }
        }
        if let defaults {
            model.useSessionDefaults(defaults)
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.apply(.projects(Fixtures.projects))
        if !inventory.isEmpty {
            model.apply(.agentInventory(inventory))
        }
        for state in states {
            model.apply(.sessionLifecycle(state))
        }
        return model
    }

    /// Fresh, empty defaults.
    static func defaults() -> SessionDefaults {
        let name = "mc-l2-tests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        store.removePersistentDomain(forName: name)
        return SessionDefaults(defaults: store)
    }
}
