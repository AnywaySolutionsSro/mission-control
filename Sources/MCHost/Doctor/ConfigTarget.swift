import Foundation
import MCProtocol

/// One agent config file the doctor can outline (spec §15.2). Nothing else can be named:
/// a tool takes one of these raw values, never a path.
enum ConfigTarget: String, CaseIterable, Sendable {
    case claudeUserSettings = "claude-user-settings"
    case claudeProjectSettings = "claude-project-settings"
    case claudeProjectLocalSettings = "claude-project-local-settings"
    case codexConfig = "codex-config"
    case codexHooks = "codex-hooks"
    case projectMcp = "project-mcp"

    /// A config file larger than this is not read.
    static let maxBytes = 1 << 20

    /// The file's place below the home folder or, for a project's file, below the project.
    var relativePath: String {
        switch self {
        case .claudeUserSettings, .claudeProjectSettings: ".claude/settings.json"
        case .claudeProjectLocalSettings: ".claude/settings.local.json"
        case .codexConfig: ".codex/config.toml"
        case .codexHooks: ".codex/hooks.json"
        case .projectMcp: ".mcp.json"
        }
    }

    /// Whether the file belongs to the attached project, not to the user.
    var isProjectScope: Bool {
        switch self {
        case .claudeProjectSettings, .claudeProjectLocalSettings, .projectMcp: true
        case .claudeUserSettings, .codexConfig, .codexHooks: false
        }
    }

    /// TOML, read by `TomlScanner`; every other target is JSON.
    var isToml: Bool { self == .codexConfig }

    /// The agent whose hooks the file may hold; nil for a file that holds none.
    var hookAgent: AgentKind? {
        switch self {
        case .claudeUserSettings, .claudeProjectSettings, .claudeProjectLocalSettings: .claude
        case .codexHooks: .codex
        case .codexConfig, .projectMcp: nil
        }
    }

    private static let hookPaths = [
        "hooks.*.*.matcher", "hooks.*.*.hooks.*.type", "hooks.*.*.hooks.*.command", "hooks.*.*.hooks.*.timeout",
    ]
    private static let claudePaths = hookPaths + [
        "model", "outputStyle", "cleanupPeriodDays", "includeCoAuthoredBy", "enableAllProjectMcpServers",
        "enabledPlugins.*", "enabledMcpjsonServers.*", "disabledMcpjsonServers.*", "permissions.defaultMode", "statusLine.type",
    ]

    private var isClaudeSettings: Bool { hookAgent == .claude }

    /// Key paths of permission rules: shown as the tool and the first word of what the rule
    /// covers (`ConfigRedactor.ruleSummary`), never as the free-form command.
    var ruleKeyPaths: [String] {
        isClaudeSettings ? ["permissions.allow.*", "permissions.deny.*", "permissions.ask.*"] : []
    }

    /// Key paths of commands shown by their first word only (`ConfigRedactor.firstWord`).
    var firstWordKeyPaths: [String] {
        isClaudeSettings ? ["statusLine.command"] : []
    }

    /// The key paths whose values the outline shows; every other value is a placeholder.
    /// `*` stands for one key or one list index. No environment, header, argument, URL or
    /// credential helper is on any list. The commands on it (a hook's, an MCP server's) are
    /// free text: what is shown of them depends on `ConfigRedactor.redactLine`.
    var shownKeyPaths: [String] {
        switch self {
        case .claudeUserSettings, .claudeProjectSettings, .claudeProjectLocalSettings: Self.claudePaths
        case .codexHooks: Self.hookPaths
        case .codexConfig:
            ["model", "model_provider", "model_reasoning_effort", "approval_policy", "sandbox_mode", "projects.*.trust_level",
             "mcp_servers.*.command", "mcp_servers.*.enabled", "mcp_servers.*.startup_timeout_sec", "features.*"]
        case .projectMcp: ["mcpServers.*.type", "mcpServers.*.command"]
        }
    }
}
