# Mission Control

Mission Control runs Claude Code sessions in tmux on a Mac Studio and lets you answer
their permission prompts from a native macOS app, on the Studio itself or from a laptop
over ssh. Safe, routine requests (reading files inside the project, editing inside the
project, running tests) are allowed by deterministic rules. Everything else waits for you,
with the reason the rules asked. Risky commands such as `git push`, `rm -rf` and `sudo`
always need an explicit decision from you.

Mission Control is open source under the [MIT licence](LICENSE). Releases are signed with
a Developer ID, notarised by Apple, and update themselves.

## Requirements

- macOS 26 on Apple silicon.
- On the Studio: [Claude Code](https://code.claude.com) (`claude`) and tmux
  (`brew install tmux`). Mission Control looks for `claude` in `~/.local/bin`,
  `/opt/homebrew/bin` and `/usr/local/bin`, and for tmux in Homebrew's prefixes and `/usr/bin`.
- On the laptop: only ssh access to the Studio with keys. The Studio user's login shell
  must be POSIX-compatible (zsh, the macOS default, or bash; not fish), because the laptop
  runs short shell commands there over ssh (see [Security model](#security-model)).
- To build and test from source: Xcode 27 (Swift 6.2 or newer, macOS 26 SDK).

## Install

Download `MissionControl-MAJOR.MINOR.PATCH.zip` from the latest
[GitHub Release](https://github.com/AnywaySolutionsSro/mission-control/releases/latest),
unzip it and move **Mission Control** to `/Applications` on each Mac. Optionally check the
download against `SHA256SUMS` from the same release:

```sh
cd ~/Downloads && shasum -a 256 -c SHA256SUMS --ignore-missing
```

The app is notarised, so macOS opens it after the usual "downloaded from the Internet"
confirmation. If macOS says it cannot verify the app, don't bypass the warning: delete the
copy and download it again.

### Updates

You install once; every later version arrives through the app's built-in updater
(Sparkle 2). It checks once a day, and **Mission Control → Check for Updates…** checks right
away. An update installs only if its appcast and its archive both carry a valid EdDSA
signature from the project's release key; installing it restarts the app. On the Studio,
pending decisions survive the restart. See [docs/RELEASING.md](docs/RELEASING.md) for how
releases are built, signed and published.

## Roles

On first launch Mission Control asks how this Mac takes part. You can change it later with
**Mission Control → Change Role…**.

- **This Mac runs the sessions** (`both`): the Studio. It runs the host engine (sessions,
  rules, decisions) and the full window.
- **Connect to my Studio** (`client`): a laptop. It shows the same window and talks to the
  Studio's host over ssh. It runs no sessions of its own.

## Set up the Studio (role: both)

1. Open Mission Control and choose **This Mac runs the sessions**.
2. Allow notifications when macOS asks.
3. The host registers itself as a login item, so it keeps running after a restart.

Only one instance can host from the same folder at a time. A second copy started on the
same Mac reports that Mission Control is already hosting, and changes nothing.

The host keeps its state in `~/Library/Application Support/MissionControl/`. The folder is
mode 0700 and holds `config.json`, the SQLite database, per-session hook settings, and the
two sockets (`control.sock` and `hook.sock`, both 0600). On first run, `config.json` is
created with:

- `projectRoots`: `["~/code"]`. The git repositories directly inside these folders are the
  projects you can start sessions in.
- `claudePath` and `tmuxPath`: resolved once. Edit them if you move either tool.
- `ntfy`: a random topic, disabled (see below).

Restart the app after editing `config.json`.

### Enable Remote Login on the Studio

The laptop reaches the host only through ssh. Turn on **System Settings › General ›
Sharing › Remote Login** and allow only your user. Use key authentication: the app runs ssh
with `BatchMode=yes`, so it never prompts for a password. Disable password logins in
`/etc/ssh/sshd_config` (`PasswordAuthentication no`, `KbdInteractiveAuthentication no`) if
the Studio is reachable from anywhere but your own network.

### Tailscale (recommended)

To use the laptop away from home, put both Macs on the same [Tailscale](https://tailscale.com)
tailnet and use the Studio's MagicDNS name (for example `you@studio.tailnet-name.ts.net`) as
the host. Do not forward port 22 on your router. Mission Control never listens on TCP; ssh
is the only way in.

## Set up the laptop (role: client)

1. Check that `ssh you@studio true` works without any prompt. Accept the host key once in
   Terminal first.
2. Open Mission Control and choose **Connect to my Studio**.
3. Enter the Studio as `you@studio` and the host's control socket:
   `/Users/<you-on-the-studio>/Library/Application Support/MissionControl/control.sock`.
   The path is filled in from the user name you type.

The laptop runs `ssh -T -o BatchMode=yes … -- you@studio "nc -U '<socket>'"`. The live
terminal view attaches to the session's tmux pane over the same kind of ssh connection.

If the Studio runs a newer Mission Control whose protocol the laptop doesn't speak yet,
the laptop stops and says "Update Mission Control on this Mac" instead of retrying.

## Phone push with ntfy (optional)

The host can send a short headline to [ntfy](https://ntfy.sh) when a decision is waiting.

1. In `~/Library/Application Support/MissionControl/config.json` on the Studio, set
   `"enabled": true` under `ntfy`, then restart the app.
2. Install the ntfy app on your phone and subscribe to the `topic` shown in `config.json`
   (on server `https://ntfy.sh`, unless you changed `server`).

The topic is random (160 bits) and is the only secret: anyone who knows it can read your
headlines. Headlines carry only the project name and a short summary, at most 120 characters,
and never tool input or transcript text. You can point `server` at a self-hosted ntfy (https).

### Approve from the phone (optional, off by default)

Settings → Notifications → "Approve from phone" on the Studio adds buttons to the push. The
phone is asked when no Mac is connected, or after 2 minutes unanswered.

- **How a tap reaches the Studio.** The button makes the phone POST a token to a second random
  topic on the same ntfy server; the Studio reads that topic over an outbound connection. No
  port is opened on the Studio.
- **What a button is.** A single-use token, valid for 10 minutes, signed with HMAC-SHA256 over
  the decision, the verdict, the expiry and a nonce. The 32-byte key is made on the Studio,
  kept in its Keychain and never sent anywhere. The Studio refuses anything unsigned, altered,
  expired, already used, issued before its last restart, or for a decision that is no longer
  waiting. Both topics are treated as public; only the signature counts.
- **What the phone may approve.** Only short `Bash` commands that the rules did not escalate,
  that the push shows in full, that name nothing outside the project and contain nothing that
  looks like a credential. For those the push carries the command text, which the ntfy server
  can read. Everything else (secrets, anything outside the project, push or deploy, destructive
  commands, every other tool) shows the project and tool only and offers Deny alone: open the
  laptop to approve. There is no setting that widens this.
- **What a leaked push topic means.** Whoever can read your pushes can press the buttons the
  Studio issued, so they could approve what the phone may approve, and deny anything. They
  cannot forge a button. Use a self-hosted ntfy if that is not acceptable.
- **Audit.** A decision made this way is recorded as decided by "phone" and shown in Decided
  for you.

## Security model

Mission Control can approve actions in shells on your machine, so it is built as
security-critical software (spec §11a):

- **No network exposure.** Unix sockets only (0600, in a 0700 folder). The peer's uid is
  checked on every connection. There are no TCP listeners and no hosted relay. The laptop
  connects only through ssh with your keys.
- **Hard rules are code, not prompts.** The always-escalate set (`git push`,
  `git reset --hard`, `git clean`, `rm -r`/`rm -f`, `sudo`, `ssh`/`scp`/`rsync`, uploading
  with `curl`, publishing, deploys, database migrations, and more) can only be allowed by your
  explicit decision. The rules see through wrappers, `bash -c`, chained commands and env
  tricks. Anything they cannot model is escalated, never allowed.
- **Reads are scoped.** Reading tools and read-only commands (`cat`, `head`, `tail`, `wc`,
  `grep`, `rg`, `find`, `ls`) are allowed without asking only inside the project, or under
  read-only toolchain folders (`/usr`, `/opt/homebrew`, Xcode, `~/.cargo/registry`, …).
  Reads of `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/Library/Keychains` and Mission Control's own
  folder always ask. Paths are resolved (symlinks followed) and checked by file identity.
  Options that follow symlinks while recursing ask, and `grep` takes only a closed set of
  options. `git diff`, `git show` and `git log` are allowed only at the repository root,
  with revisions or paths inside the project (never `--no-index`, absolute paths or `..`).
- **Untrusted input everywhere.** Hook payloads, socket lines and config are decoded with
  strict `Codable` and capped at 1 MiB per line. Commands, paths and diffs are shown as plain
  text with every hidden or control character made visible, never as Markdown or HTML.
- **Nothing is approved unseen.** A command or edit that the card cannot show in full (cut,
  multi-line, or with hidden characters) has no Approve button until you open it in full.
  Edits show the resolved target path first. A request too large to show at all can only be
  denied, or answered in the terminal.
- **Safe process handling.** tmux, ssh and git run with argument arrays, never shell strings.
  Over ssh, the laptop sends exactly two fixed remote command strings, run by the Studio
  user's login shell: `nc -U '<socket>'` for the control connection, and
  `PATH=<Homebrew folders>:$PATH tmux -L <server> attach -t '=<session>'` for the live
  terminal, with the session name validated and quoted. Text sent to sessions is passed
  literally.
- **Fail safe.** Any error, timeout or ambiguity in the decision path means no decision. Claude
  then shows its normal prompt in the terminal. Nothing is ever allowed on error.
- **Privacy.** ntfy gets headlines only (with "Approve from phone" on, also the short commands
  it may approve). All data stays on the Studio.
- **Audit.** Every decision (by rule, by you, or by you from the phone) is recorded with who,
  what and why.

### Known residual risks

- **Allowed build and test commands run project code.** Rules allow commands such as
  `swift test`, `npm test`, `go test`, `cargo build` and `make test` without asking, and
  these run whatever the project defines. A malicious or prompt-injected change to a test,
  build script or `package.json` therefore runs with your user's rights without a prompt.
  Only use Mission Control on repositories you trust. The recommended next step is
  sandboxed workers: run sessions in a restricted macOS sandbox or a separate user or VM.
- **Edits and reads inside the project are allowed.** Writes outside the project root and
  to control files are escalated, and reads are limited to the project and toolchain
  folders. Inside the project nothing asks, so a later allowed build can run code the agent
  just wrote.
- **What path checks cannot see.**
  - *Hard links:* a hard link inside the project to a file elsewhere on the same volume
    looks like a project file to both the path and the identity check.
  - *Time of check to time of use:* paths are resolved when the request arrives. A process
    that swaps a symlink between that check and the tool's own access can redirect it.
  - *Git `commondir`:* read-only git commands are allowed at a real repository's root, but a
    repository's `commondir` file can point git at another directory's config.
- **First run in a new project.** Claude Code asks whether you trust the folder before
  anything else (default answer: *No, exit*). Answer it in the session's live terminal.
- Anyone with your ssh key or a shell as your user on the Studio can approve requests.

## Development

Building from source needs Xcode 27. A source build is ad hoc signed and is not
notarised; build it only from source you have read.

```sh
scripts/install.sh --local             # the gate, then build, sign ad hoc and copy to /Applications
scripts/install.sh --to you@laptop     # the same app pushed to a laptop over ssh (rsync)
scripts/check.sh        # the merge gate: build, 100% coverage, no debug output in Sources/
MC_SKIP_CHECK=1 scripts/build-app.sh   # fast local bundle without the gate (loud warning)
scripts/build-app.sh    # the gate, then build/AI Mission Control.app
scripts/e2e.sh          # end-to-end test of the built bundle
MC_E2E_REAL=1 scripts/e2e.sh           # also one run of the real claude
```

`scripts/e2e.sh` starts the bundle's binary headless (`MissionControl --host-only`) with a
temporary `MC_HOST_ROOT` and a private tmux server (`MC_TMUX_SERVER`, honoured only with
`--host-only`). A fake `claude` asks permission through the real `mc-hook`, and the script
drives the control socket with `nc -U` JSON lines: `hello` → snapshot, `startSession`,
`decisionCreated`, then `decide`. It covers a user allow, a rule auto-allow (no decision
shown) and a user deny with a message. With `MC_E2E_REAL=1` it also asks the real `claude` to
run `git push --dry-run` in a scratch repository with no remote, accepts that folder's trust
dialog, checks that a pending decision appears, and denies it. That run uses a little of your
Claude usage and adds the temporary folder to Claude Code's trusted folders. The e2e script
needs `tmux`, `jq` and `nc`. It never touches your real host folder or your own tmux
servers, and it removes everything it creates.
