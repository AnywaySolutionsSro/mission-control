# Security policy

Octopod approves shell actions of AI coding agents on your machine, so we treat
every security report as high priority. It drives each agent through the agent's own
structured protocol (Claude Code's `claude -p` stream-json, Codex's `codex app-server`):
a permission request arrives as a protocol message and is answered the same way. Octopod
installs no hooks of its own, types into no terminal and reads no screen.

## Reporting a vulnerability

**Do not open a public issue, discussion or pull request for a vulnerability.**

Report it privately through GitHub:
<https://github.com/AnywaySolutionsSro/octopod/security/advisories/new>
(**Security** tab → **Report a vulnerability**).

Please include:

- what an attacker can do and under which conditions (for example "a crafted agent protocol
  message gets a command approved without the user", "a malicious appcast installs an update");
- the version (**Octopod → About Octopod**, or the release tag) and macOS version;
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
- getting anything but Octopod's control channel, a session attach or a forward of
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

The boundary Octopod defends is **your macOS user account** on each Mac. Anything
that already runs as you on the Studio or the laptop is inside that boundary, and several
controls are deliberately client-side. Knowing which is which matters when you decide how
far to trust a session.

- **From a laptop, the host itself wants proof that you were there.** When you set up the
  app's key, the laptop also makes an approval key in its Secure Enclave, which signs only
  after Touch ID or your password; its public half goes onto the Studio's
  `authorized_keys` line with the SSH key (`mc-relay --presence`). On a connection that
  came through that line, the host applies an approval of a request the rules escalated,
  a session that accepts edits or runs without asking, a change to the Supervisor's notes,
  and a terminal attach only with a fresh signature (two minutes, used once) over exactly
  that request. A copied SSH key, a
  process riding the laptop's ssh connection, or anyone on a laptop whose line has no
  approval key cannot make one. Ordinary approvals ("not covered by rules") and denials
  need no proof; the app lock and "ask again before approving" still guard them in the
  window.
- **On the Studio itself the host trusts your account.** Its control socket is open to
  processes of your user only (mode 0600 in a 0700 folder, peer uid checked), and a
  connection that did not come through `mc-relay` needs no proof: a process running as you
  on the Studio (which includes a session's agent, if it is tricked into it) can send an
  approval. The lock keeps a person at your unlocked Mac out of the app; it is not a
  barrier against software running as you. Settings is behind the same lock as the main
  window, and re-pinning the Studio or going back to your own SSH keys asks for Touch ID.
- **The app's SSH key has no passphrase** (it must work unattended) and is restricted on
  the Studio instead: it can only run `mc-relay`, which bridges to the control socket,
  attaches to a tmux window Octopod itself opened (a session opened in a terminal, or the
  Claude sign-in window), or carries a live session's dev-server port. An attach needs the
  laptop's fresh signature for that exact window, checked by the host before `mc-relay`
  starts tmux. The app's tmux server runs without a prefix key or any key binding, so an
  attached client can type into its pane and do nothing else. Treat a copy of that key as
  read access to your sessions and much of their control, and revoke it (Settings →
  Security) if a laptop is lost. Without Touch ID, the key alone can still:
  - send messages to sessions, and start sessions in **Ask** (`rules`) or **Plan** mode with
    a prompt (a prompt that names a file outside the project or a secret needs Touch ID);
  - approve requests that the rules cover (only requests the rules escalate need Touch ID);
  - confirm a previewed git action (`confirmGitAction`: commit, push, merge and the like);
  - interrupt sessions, end and retire them;
  - reach a live session's dev-server port through a forward.
- **"New device" alerts rely on `mc-relay` saying who connects.** The host accepts that
  announcement only from a process whose executable is its own installed `mc-relay`, so
  no other program (for example `nc -U`) can announce or pre-register a device. A process
  that can start `mc-relay` itself with an environment of its choosing already runs as you.
- **"New device" alerts are rate limited:** at most five new devices are recorded an
  hour (one push says when more keep trying), and the list keeps the 500 most recent.
- **Approve from phone** goes through your ntfy server. Whoever runs that server, or
  learns your topic, can read the push and press its buttons. So the phone may only ever
  approve a plain test run (`npm test`, `swift test`, `pytest`, …; no options, no shell
  syntax) that runs inside the session's own checkout, each button is bound to the exact
  command it was shown for, and everything else is deny-only. Use a private or self-hosted ntfy server.
- **An agent's "trust this folder?" is never answered for you.** Trusting lets that
  folder's own hooks and MCP servers run outside Octopod's approvals; you answer it in a
  terminal (*Open in terminal*), and nothing in Octopod answers it. Until then a Codex
  session there reads only and asks before every change.
- **Git run by the app** (the Git panel, push, draft pull request, the review, worktrees,
  housekeeping, the supervisor's reads) runs in a sandbox that lets git start only its own
  programs: no hook, filter, pager, signature program, external diff, textconv or credential
  helper of a repository runs, whenever it was configured. GitHub's `gh` runs in the same
  sandbox, with every git it starts. The app reads only the checkout it was pointed at and
  never publishes the default branch. A push runs from a directory of the app's own and
  goes to exactly the commit and the one address the preview showed; nothing in the
  repository's config (push URLs, rewrites, options, hooks of a local destination) takes
  part, and it signs in with your own git config only.
  Two limits are known (docs/technical/security.md, "Known gaps"): a push to another
  machine runs your own ssh and credential helpers outside that sandbox, and an edit made
  in the same second as git's last look, with its timestamp put back, is invisible to git.

Reports that show a way *across* the account boundary, or around a control described
here as enforced, are in scope.

## Supported versions

Only the latest release is supported. Installed copies update themselves, so fixes ship
as a new release rather than as backports.
