import Foundation
import MCProtocol

/// Spec §9.1 as data: what Octopod does with each of Claude Code's built-in commands.
///
/// Keys are command names without the slash. A built-in that is in no table is sent to the
/// CLI as typed (passthrough). The tables apply to the CLI's built-ins only: a command the
/// user, a project or a plugin defines is always passthrough, whatever it is called.
///
/// Every string here is Octopod's own. Nothing in this file is read from the agent.
enum ClaudeParity {
    /// Run by the host through a control request, or by the engine (`add-dir`, `export`).
    static let native: [String: SessionCommand.Name] = [
        "context": .context, "usage": .usage, "cost": .usage, "stats": .usage, "status": .status, "mcp": .mcpList,
        "permissions": .permissionRules, "hooks": .hooks, "memory": .memoryFiles, "rewind": .rewindFiles,
        "add-dir": .addDirectory, "export": .export, "reload-plugins": .reloadPlugins, "reload-skills": .reloadSkills,
    ]

    /// Something the client already has a control for. `plan` is the mode switch, `todos` the
    /// task list.
    static let ui: [String: AgentCommandInfo.Surface] = [
        "model": .model, "effort": .effort, "plan": .mode, "resume": .resume, "rename": .rename, "help": .help,
        "todos": .plan, "exit": .endSession,
    ]

    private static let interactiveForm = "This is an interactive form that writes account or user settings."

    /// Only the CLI's own TUI can do it. The value says why, and is shown to the user.
    static let terminalOnly: [String: String] = [
        "login": "Signing in is an interactive browser flow in a terminal.",
        "logout": "Signing out is done with the CLI in a terminal.",
        "plugin": "The plugin marketplace is interactive, and installing a plugin changes your configuration.",
        "sandbox": interactiveForm, "privacy-settings": interactiveForm, "install-github-app": interactiveForm,
        "feedback": interactiveForm,
    ]

    /// They change how the TUI draws or reads keys, or only make sense there: never shown.
    static let hidden: Set<String> = [
        "color", "focus", "vim", "theme", "terminal-setup", "statusline", "keybindings", "ide", "heapdump", "extra-usage",
    ]

    /// Passthrough commands that write the user's or the project's agent configuration
    /// (settings, output styles, agent files, the fast-mode default). They are sent when the
    /// user types them (ruling R13); the palette marks the row.
    static let changesUserConfig: Set<String> = ["config", "output-style", "autocompact", "advisor", "import", "agents", "fast"]

    /// True when `command` needs a presence proof from a laptop: it changes what the agent
    /// may do, which files it holds or what the user's configuration says, or it starts
    /// something outside this conversation. `ClientMessage.runCommand` carries the proof; the
    /// engine checks it before `perform`. Every command is named here: a new one does not
    /// compile until it is decided.
    static func needsPresence(_ command: SessionCommand) -> Bool {
        switch command {
        // A dry run changes nothing.
        case .rewindFiles(_, let dryRun): !dryRun
        case .rewindConversation, .fork, .mcpReconnect, .mcpToggle, .mcpLogin, .reloadPlugins, .reloadSkills, .addDirectory,
             .memoryMode:
            true
        case .compact, .newConversation, .review, .mcpList, .context, .usage, .status, .permissionRules, .hooks, .memoryFiles,
             .stopTask, .taskOutput, .export, .goal, .queueList, .queueDelete, .cleanBackground:
            false
        // Never run; if it ever were, not without the user.
        case .unknown: true
        }
    }

    /// Built-ins whose native command needs presence, or whose text form can change settings
    /// (`/mcp disable`, `/permissions`): typed as a message they would go round that check.
    static let presenceText: Set<String> = ["rewind", "add-dir", "reload-plugins", "reload-skills", "mcp", "permissions"]

    /// Names that are never sent as a message's text: `send` refuses a message whose first
    /// word is `/` and one of these. They need presence, a terminal, or are not offered at
    /// all; the palette is the way to them.
    static let notAsText: Set<String> = presenceText.union(terminalOnly.keys).union(hidden)

    /// What the palette says about a row Octopod adds itself, when the CLI did not list it.
    static let summaries: [String: String] = [
        "context": "Show what fills the context window",
        "usage": "Show this session's usage and the subscription's limits",
        "cost": "Show what this session has used",
        "stats": "Show this session's usage and the subscription's limits",
        "status": "Show the model and effort the session runs with",
        "mcp": "List the MCP servers and their state",
        "permissions": "List the permission rules in effect",
        "hooks": "List the hooks that run in this session",
        "memory": "List the memory files loaded into the context",
        "rewind": "Rewind files to an earlier message",
        "add-dir": "Add a folder the session may work in",
        "export": "Export the conversation as Markdown",
        "reload-plugins": "Reload plugins from disk",
        "reload-skills": "Reload skills from disk",
        "model": "Choose the model",
        "effort": "Choose the reasoning effort",
        "plan": "Switch to plan mode",
        "resume": "Resume an earlier conversation",
        "rename": "Rename the session",
        "help": "List the commands",
        "todos": "Show the task list",
        "exit": "End the session",
        "login": "Sign in to Claude",
        "logout": "Sign out of Claude",
        "plugin": "Browse and install plugins",
        "sandbox": "Change the sandbox settings",
        "privacy-settings": "Change the privacy settings",
        "install-github-app": "Install the GitHub app",
        "feedback": "Send feedback about Claude Code",
    ]

    /// The rows Octopod adds itself when the CLI did not list them, in the palette's order:
    /// every name of `native`, `ui` and `terminalOnly`, with its summary.
    static let ownRows: [(name: String, summary: String)] = summaries.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }

    /// Names that are in more than one table. Empty: every name has one meaning.
    static let overlaps = repeated(in: [Set(native.keys), Set(ui.keys), Set(terminalOnly.keys), hidden, changesUserConfig])

    /// The names that are in more than one of `tables`.
    static func repeated(in tables: [Set<String>]) -> Set<String> {
        var seen: Set<String> = []
        return Set(tables.joined().filter { !seen.insert($0).inserted })
    }

    /// What a built-in called `name` does.
    static func route(builtin name: String) -> AgentCommandInfo.Route {
        if let command = native[name] { return .native(command) }
        if let surface = ui[name] { return .ui(surface) }
        if let reason = terminalOnly[name] { return .terminal(reason: reason) }
        return .passthrough
    }
}
