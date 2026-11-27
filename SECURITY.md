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
- the version (`Mission Control → About`, or the release tag) and macOS version;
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
- the update path: anything that gets an update installed without a valid EdDSA signature
  from the project's Sparkle key and a matching Developer ID signature;
- secrets in logs, notifications or the repository; weaknesses in the release workflows.

Out of scope: attacks that already require the user's unlocked account, root, or the
user's SSH private key; issues in Claude Code, tmux, ssh or macOS themselves (report those
upstream).

## Supported versions

Only the latest release is supported. Installed copies update themselves, so fixes ship
as a new release rather than as backports.
