# Glossary

**Accept edits.** A permission mode: file edits run without asking; commands still follow the rules.

**Agent.** The coding assistant a session runs: Claude (Claude Code) or Codex.

**Allow everything.** A permission mode with no approvals at all: the agent can run any command, push and delete. Shown in red, with a **bypass** badge.

**App lock.** The laptop's Touch ID lock on the whole app.

**App's key.** The ssh key that only Octopod uses on the laptop. On the Studio it can only reach Octopod, never a shell.

**Approval.** A request from a session that waits for you to Approve, Deny or Reply.

**Approval key.** A key in the laptop's Secure Enclave. The laptop signs sensitive requests with it after Touch ID, and the Studio checks the signature.

**Artifact.** A file a session made or changed, a build output, or a file you pinned.

**Attention card.** A card in Needs you for something other than an approval: a question, an error, an expired login, a usage limit, a screen only the terminal can answer, a finished turn, or a session that seems stuck.

**Conversation view.** The session shown as a chat. **Open in terminal** shows the agent's own terminal instead.

**Dangerous request.** A request the rules always send to you, such as a push, a delete, reading a secret, or anything outside the project.

**Decided for you.** The area listing recent decisions made without you: by a rule, or by the host when a request expired.

**Host.** The part of Octopod on the Studio that runs sessions, applies the rules and keeps decisions.

**Housekeeping.** Finding and removing what AI work left behind on the Studio: spare worktrees, build folders and old scratchpads.

**Inbox.** The area with everything waiting on you.

**Kept worktree.** A session's worktree that still held work when the session ended, so it wasn't removed.

**Laptop.** A Mac in the role **Connect to my Studio**. It runs no sessions.

**Needs you.** The list of approvals, questions and attention cards, on Home and in the Inbox.

**Inspector.** The column on the right of a conversation (⌃⌘I): agents, plan, changes, artifacts, ports, context and usage, MCP servers.

**ntfy.** The push service Octopod uses to reach your phone.

**Permission mode.** How much a session may do without asking: **Rules engine**, **Accept edits**, **Plan** or **Allow everything**.

**Pinned host key.** The Studio's ssh host key, which the laptop trusts after you confirm its fingerprint with **It Matches**.

**Plan.** The agent's list of steps, shown in the inspector; the current step is in the session header.

**Project.** A folder on the Studio that sessions work in.

**Project source.** A folder whose git repositories the Studio suggests as projects.

**Suggestion.** A repository in a project source that isn't a project yet. Adding it makes it one.

**Suggestions (the supervisor's).** The quiet list on Home of updates, problems and ideas the supervisor found by itself. See [Suggestions](suggestions.md).

**Proposal.** A card from the supervisor (a session, a message, a logo or a clean-up) that does nothing until you click.

**Queued message.** A message the agent will read after its current step. Also, an approval the laptop holds while it reconnects.

**Waiting message.** A message typed while the Studio is out of reach. It waits above the composer and goes when the Studio is back.

**Reply.** Deny a request with a message telling the agent what to do instead.

**Rules engine.** Octopod's fixed rules that allow safe requests and send the rest to you. Also the default permission mode.

**Session.** One agent conversation working in one project on the Studio.

**Studio.** The Mac in the role **This Mac runs the sessions**.

**Supervisor.** An assistant, paid from an API key with a monthly cap, that summarises projects, suggests ideas and answers questions. It only proposes.

**Terminal view.** The agent's own terminal, shown live in the session while it is open in a terminal (**Open in terminal**, ⌘T).

**Trust prompt.** An agent's question whether it may trust a new project folder.

**Worktree.** A separate copy of a git project, on its own `mc/…` branch, so a session doesn't share files with others.
