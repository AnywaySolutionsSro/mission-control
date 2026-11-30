# Octopod user manual

Octopod is a native macOS app for running AI coding sessions on one Mac and working with them from another.

- A **Studio** (a Mac that stays on, such as a Mac Studio) runs Claude Code and Codex sessions.
- You use those sessions in Octopod on the Studio itself, or from a laptop over ssh, usually through Tailscale.
- Safe, routine requests from a session run on their own: reading files in the project, editing in the project, running tests. Everything else waits for you as a card with Approve and Deny, and the card says why the rules asked.
- Risky commands such as `git push`, `rm -rf` and `sudo` always need your decision.

Nothing runs on the laptop. It shows the Studio's sessions, sends your answers back, and can open a session's dev server in the laptop's browser.

This manual describes what you see and do. The [README](../../README.md) covers requirements, the security model and building from source. [SECURITY.md](../../SECURITY.md) explains how to report a security problem.

> **Being rebuilt.** How sessions run (a Claude Code or Codex terminal app inside tmux on the Studio) is being rebuilt; see the [structured sessions design](../superpowers/specs/2026-11-29-structured-sessions-design.md). The pages marked with this note describe today's behaviour, and that part will change.

## Contents

### Getting started

1. [Installing and updating](installing-and-updating.md)
2. [First run and roles](first-run-and-roles.md): the Studio and the laptop
3. [Connecting the laptop](connecting-the-laptop.md): keys, the pinned host key, Touch ID confirmations
4. [Finding your way around](the-window.md): Home, Inbox, Sessions, Decided for you, Supervisor, Dashboard, the command palette, the menu bar

### Daily work

5. [Projects and project sources](projects.md)
6. [Sessions](sessions.md): starting, naming, switching, resuming, ending, the terminal
7. [The conversation and the composer](conversation-and-composer.md): attachments, `@` mentions, `/` commands and the command palette, queued messages
8. [Approvals](approvals.md): rules, permission modes, phone approvals, plans, forms and "for this session"
9. [Questions and plans](questions-and-plans.md)
10. [Agents and sign-in](agents-and-sign-in.md): signing Claude and Codex in, updates, defaults
    - [MCP servers](mcp-servers.md): listing, adding, editing, removing and signing in to them
11. [The project page and the supervisor](project-page-and-supervisor.md): summary, ideas, chat, proposal cards, budget, the Supervisor page, memory, asking from anywhere
    - [Suggestions](suggestions.md): the quiet list of updates, problems and ideas, its keys, and what an update does
12. [Git, worktrees and change review](git-and-review.md)
13. [Artifacts and ports](artifacts-and-ports.md)

### Looking after the Studio

14. [Health and housekeeping](health-and-housekeeping.md)
15. [Notifications](notifications.md): on the Mac and on your phone
16. [Settings](settings.md)

### Reference

17. [Keyboard shortcuts](keyboard-shortcuts.md)
18. [Troubleshooting](troubleshooting.md)
19. [Glossary](glossary.md)
