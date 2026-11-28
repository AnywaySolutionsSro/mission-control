# Security policy

Mission Control approves shell actions of AI coding agents on your machine, so we treat
every security report as high priority.

## Reporting a vulnerability

**Do not open a public issue, discussion or pull request for a vulnerability.**

Report it privately through GitHub:
<https://github.com/AnywaySolutionsSro/mission-control/security/advisories/new>
(**Security** tab → **Report a vulnerability**).

Please include:

- what an attacker can do and under which conditions (for example "a crafted hook payload
  gets a command approved without the user", "a malicious appcast installs an update");
- the version (**Mission Control → About Mission Control**, or the release tag) and macOS version;
- steps or a proof of concept, kept as small and harmless as possible.

You will get an acknowledgement within 3 working days and an assessment within 10. We
fix confirmed issues in a new release, which reaches installed copies through the
built-in updater, and credit you in the advisory unless you prefer otherwise. Please give
us a reasonable time to ship the fix before disclosing publicly.

## Scope

In scope, for example:

- approving, auto-allowing or forging a decision without the user;
- escaping the always-escalate rules;
- reaching the control socket other than through the user's own SSH access;
- getting anything but Mission Control's control channel, a session attach or a forward of
  a live session's own dev-server port out of the app's restricted SSH key (`mc-relay`),
  or past its `authorized_keys` options;
- approving on a locked laptop, or a dangerous request without the re-authentication the
  user asked for;
- the update path: anything that gets an update installed, or an appcast accepted, without a
  valid EdDSA signature from the project's Sparkle key. That key is the trust anchor: Sparkle
  checks that an update's code signature is valid, but not that it comes from the project's
  Developer ID team;
- secrets in logs, notifications or the repository; weaknesses in the release workflows.

Out of scope: attacks that already require the user's unlocked account, root, or the
user's SSH private key; issues in Claude Code, tmux, ssh or macOS themselves (report those
upstream).

## What the controls do and do not promise

The boundary Mission Control defends is **your macOS user account** on each Mac. Anything
that already runs as you on the Studio or the laptop is inside that boundary, and several
controls are deliberately client-side. Knowing which is which matters when you decide how
far to trust a session.

- **Touch ID before Approve, and the app lock, are enforced in the app's window, not by
  the host.** The host applies an approval from any connection on its control socket,
  which is open to processes of your user only (mode 0600 in a 0700 folder, peer uid
  checked). A process running as you on the Studio (which includes a session's agent, if
  it is tricked into it), or one on the laptop that can use the app's SSH key, can
  therefore send an approval without the prompt. The lock keeps a person at your unlocked
  Mac out of the app; it is not a barrier against software running as you. Settings is
  behind the same lock as the main window.
- **The app's SSH key has no passphrase** (it must work unattended) and is restricted on
  the Studio instead: it can only run `mc-relay`, which bridges to the control socket,
  attaches to one of the app's own tmux sessions, or carries a live session's dev-server
  port. The app's tmux server runs without a prefix key or any key binding, so an attached
  client can type into its pane and do nothing else. Treat a copy of that key as access to
  your sessions, and revoke it (Settings → Security) if a laptop is lost.
- **"New device" alerts rely on `mc-relay` saying who connects.** The host accepts that
  announcement only from a process whose executable is its own installed `mc-relay`, so
  no other program (for example `nc -U`) can announce or pre-register a device. A process
  that can start `mc-relay` itself with an environment of its choosing already runs as you.
- **Approve from phone** goes through your ntfy server. Whoever runs that server, or
  learns your topic, can read the push and press its buttons. So the phone may only ever
  approve a plain test run (`npm test`, `swift test`, `pytest`, …; no options, no shell
  syntax), each button is bound to the exact command it was shown for, and everything else
  is deny-only. Use a private or self-hosted ntfy server.
- **An agent's "trust this folder?" is never answered for you.** Trusting lets that
  folder's own hooks and MCP servers run outside Mission Control's approvals; it shows as
  a card and is answered only by your click (Claude Code) or in the terminal (Codex).
- **Git run by the app** (the Git panel, push, draft pull request, the review) never runs
  a repository's hooks, ssh command, signature program or `ext::` remote, never publishes
  the default branch, and pushes exactly the commit and destination the preview showed.
  A repository's own `credential.helper` is still honoured, as git needs one to push.

Reports that show a way *across* the account boundary, or around a control described
here as enforced, are in scope.

## Supported versions

Only the latest release is supported. Installed copies update themselves, so fixes ship
as a new release rather than as backports.
