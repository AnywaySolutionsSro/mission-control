import Foundation
import MCProtocol

/// Spec §9.2 as data: what Octopod does with each of Codex's built-in slash commands.
///
/// app-server does not publish the TUI's built-ins and does not read a slash command in a
/// message, so the rows here are Octopod's own list, checked by eye against the strings of
/// the supported binary (0.172.0). Names are without the slash.
///
/// Every string in this file is Octopod's own. Nothing here is read from the agent.
enum CodexParity {
    private static let interactive = "This is an interactive screen of the Codex terminal app."
    private static let writesConfig = "It writes your global Codex configuration, which Octopod never does."

    /// The palette's rows, in its order: a native command, a control the client already has,
    /// text the driver sends as a turn (`init`), or a terminal with the reason why.
    static let commands: [AgentCommandInfo] = [
        row("model", "Choose the model and the reasoning effort", .ui(.model)),
        row("fast", "Choose the model's speed", .ui(.model)),
        row("approvals", "Choose what Codex may do without asking", .ui(.mode)),
        row("permissions", "Choose what Codex may do without asking", .ui(.mode)),
        row("plan", "Switch to plan mode", .ui(.mode)),
        row("review", "Review changes and find issues", .native(.review)),
        row("diff", "Show the changes in Review", .ui(.review)),
        row("mention", "Mention a file", .ui(.mention)),
        row("ps", "List background terminals", .ui(.background)),
        row("compact", "Summarize the conversation to free context", .native(.compact)),
        row("new", "Start a new conversation in this session", .native(.newConversation)),
        row("clear", "Start a new conversation in this session", .native(.newConversation)),
        row("resume", "Resume an earlier conversation", .ui(.resume)),
        row("fork", "Fork the conversation into a new session", .native(.fork)),
        row("rename", "Rename the session", .ui(.rename)),
        row("status", "Show the model, the mode and the folder's trust", .native(.status)),
        row("usage", "Show the subscription's usage limits", .native(.usage)),
        row("mcp", "List the MCP servers and their state", .native(.mcpList)),
        row("init", "Create an AGENTS.md file with instructions for Codex", .passthrough, changesUserConfig: true),
        row("skills", "List the commands and skills", .ui(.help)),
        row("clean", "Stop all background terminals", .native(.cleanBackground)),
        row("stop", "Stop all background terminals", .native(.cleanBackground)),
        row("goal", "Set, show or clear the goal of a long-running task", .native(.goal), hint: "[objective]"),
        row("memories", "Turn memory use on or off for this conversation", .native(.memoryMode)),
        row("hooks", "List the hooks that run in this folder", .native(.hooks)),
        row("export", "Export the conversation as Markdown", .native(.export)),
        row("quit", "End the session", .ui(.endSession)),
        row("exit", "End the session", .ui(.endSession)),
        row("apps", "Manage apps", .terminal(reason: "Installing and managing apps writes your Codex configuration.")),
        row("plugins", "Browse plugins", .terminal(reason: "Installing and managing plugins writes your Codex configuration.")),
        row("agent", "Open the agent command center", .terminal(reason: "The agent command center is a screen of the Codex terminal app.")),
        row("subagents", "Switch between this session's subagents", .terminal(reason: interactive)),
        row("side", "Start a side conversation", .terminal(reason: "The side conversation is an overlay of the Codex terminal app. Fork is the equivalent.")),
        row("btw", "Start a side conversation", .terminal(reason: "The side conversation is an overlay of the Codex terminal app. Fork is the equivalent.")),
        row("recap", "Summarize the conversation now", .terminal(reason: "The recap is written by the Codex terminal app itself.")),
        row("logout", "Log out of Codex", .terminal(reason: "It changes the global login for every Codex client.")),
        row("feedback", "Send logs to the maintainers", .terminal(reason: "It is an interactive upload of your logs.")),
        row("experimental", "Toggle experimental features", .terminal(reason: writesConfig)),
        row("debug-config", "Show the config layers", .terminal(reason: "It prints the layers of your global Codex configuration in the terminal.")),
        row("settings", "Configure Codex preferences", .terminal(reason: writesConfig)),
        row("import", "Import setup and chats from Claude Code", .terminal(reason: writesConfig)),
        row("prompts", "Run or save reusable prompts", .terminal(reason: writesConfig)),
        row("setup-default-sandbox", "Set up the elevated agent sandbox", .terminal(reason: writesConfig)),
        row("daybreak", "Turn Daybreak on or off", .terminal(reason: "It changes a setting of your Codex account.")),
        row("archive", "Archive this conversation", .terminal(reason: "It changes Codex's own list of saved conversations.")),
        row("delete", "Delete this conversation for good", .terminal(reason: "It deletes a saved conversation from Codex's own storage.")),
        row("worktree", "Continue in a new worktree", .terminal(reason: "Codex's own worktrees are made by its terminal app. Octopod makes a worktree with a new session.")),
        row("cd", "Change the working directory", .terminal(reason: "A session's folder is fixed in Octopod. Start a new session in the other folder.")),
        row("app", "Continue this session in the Desktop app", .terminal(reason: "It hands the conversation to the Codex Desktop app.")),
        row("ide", "Include context from your IDE", .terminal(reason: "It connects the Codex terminal app to an IDE on the same machine.")),
        row("daemon", "Manage the local background server", .terminal(reason: "It manages Codex's own background service.")),
        row("rc", "Manage remote control", .terminal(reason: "It manages remote control of Codex's own background service.")),
        row("warnings", "View retained warnings", .terminal(reason: interactive)),
        row("rollout", "Print the rollout file path", .terminal(reason: "It prints a path inside your Codex folder in the terminal.")),
    ]

    /// Built-ins whose function Octopod has, but not as a palette row: the value names where.
    static let elsewhere: [String: String] = ["copy": "the conversation", "pwd": "Session info"]

    /// They change how the TUI draws, reads keys or speaks, are gone in the supported
    /// version, or are Codex's own debugging: never shown.
    static let hidden: Set<String> = [
        "theme", "statusline", "title", "keymap", "vim", "raw", "realtime", "voice", "pet", "personality", "undo",
        "test-approval", "debug-m-drop", "debug-m-update",
    ]

    /// Every built-in name Octopod knows. A skill of one of these names is not listed: a
    /// row of the agent's must never stand where a built-in is expected. A message that
    /// begins with `/` and one of them is refused (`send`): app-server reads no slash
    /// command, so the text would only reach the model, and the palette is the way to them.
    /// `/init` alone is the exception.
    static let names: Set<String> = Set(commands.map(\.name)).union(elsewhere.keys).union(hidden)

    /// Names that are in more than one of the three tables, or twice in `commands`. Empty.
    static let overlaps: Set<String> = {
        var seen: Set<String> = []
        let all = commands.map(\.name) + Array(elsewhere.keys) + Array(hidden)
        return Set(all.filter { !seen.insert($0).inserted })
    }()

    /// True when `command` needs a presence proof from a laptop: it changes what the agent
    /// may do, what it holds or what it loads, or it starts something outside this
    /// conversation (a fork). `ClientMessage.runCommand` carries the proof; the engine checks
    /// it before `perform`. Every command is named here: a new one does not compile until it
    /// is decided.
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

    /// What `send` answers a message that begins with a built-in's name.
    static func paletteOnly(_ name: String) -> String {
        "Use the command palette for /\(name)"
    }

    private static func row(
        _ name: String, _ summary: String, _ route: AgentCommandInfo.Route, hint: String? = nil, changesUserConfig: Bool = false
    ) -> AgentCommandInfo {
        AgentCommandInfo(
            name: name, summary: summary, argumentHint: hint, aliases: [], source: .builtin, route: route,
            changesUserConfig: changesUserConfig)
    }

    /// What the TUI's `/init` sends as a turn: Codex's own text, copied from the 0.172.0
    /// binary byte for byte. A message that is exactly `/init` is sent as this.
    static let initPrompt = """
        Generate a file named AGENTS.md that serves as a contributor guide for this repository.
        Before writing, check whether AGENTS.md already exists in the current working directory. If it does, do not overwrite or modify it.
        Your goal is to produce a clear, concise, and well-structured document with descriptive headings and actionable explanations for each section.
        Follow the outline below, but adapt as needed — add sections if relevant, and omit those that do not apply to this project.

        Document Requirements

        - Title the document "Repository Guidelines".
        - Use Markdown headings (#, ##, etc.) for structure.
        - Keep the document concise. 200-400 words is optimal.
        - Keep explanations short, direct, and specific to this repository.
        - Provide examples where helpful (commands, directory paths, naming patterns).
        - Maintain a professional, instructional tone.

        Recommended Sections

        Project Structure & Module Organization

        - Outline the project structure, including where the source code, tests, and assets are located.

        Build, Test, and Development Commands

        - List key commands for building, testing, and running locally (e.g., npm test, make build).
        - Briefly explain what each command does.

        Coding Style & Naming Conventions

        - Specify indentation rules, language-specific style preferences, and naming patterns.
        - Include any formatting or linting tools used.

        Testing Guidelines

        - Identify testing frameworks and coverage requirements.
        - State test naming conventions and how to run tests.

        Commit & Pull Request Guidelines

        - Summarize commit message conventions found in the project’s Git history.
        - Outline pull request requirements (descriptions, linked issues, screenshots, etc.).

        (Optional) Add other sections if relevant, such as Security & Configuration Tips, Architecture Overview, or Agent-Specific Instructions.
        """
}
