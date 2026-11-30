# Octopod

> **Renamed.** Octopod was called *AI Mission Control* (repository
> `AnywaySolutionsSro/mission-control`) until 2026-11-28. Nothing needs redoing after the
> update: on its first start the app moves `~/Library/Application Support/MissionControl`
> to `…/Octopod` and leaves a link at the old path, so running sessions, the laptop's
> pairing and the Studio's `authorized_keys` line keep working. Settings, keychain items,
> notification permission and the login item are kept (the bundle identifier stays
> `app.missioncontrol.MissionControl`). A copy updated in place may still be named
> *AI Mission Control.app* in `/Applications`; you can rename it to *Octopod.app*. Older
> plans and specs under `docs/` keep the old name.

Octopod runs Claude Code and Codex sessions on a Mac Studio and lets you answer
their permission requests from a native macOS app, on the Studio itself or from a laptop
over ssh. Each session's agent is driven through its own structured protocol: Claude Code
through `claude -p` with stream-json, Codex through `codex app-server`. Nothing is typed
into a terminal and no screen is read. Safe, routine requests (reading files inside the project, editing inside the
project, running tests) are allowed by deterministic rules. Everything else waits for you,
with the reason the rules asked. Risky commands such as `git push`, `rm -rf` and `sudo`
always need an explicit decision from you.

Octopod is open source under the [MIT licence](LICENSE). Releases are signed with
a Developer ID, notarised by Apple, and update themselves.

## Requirements

- macOS 26 on Apple silicon.
- On the Studio: [Claude Code](https://code.claude.com) (`claude`), Codex (`codex`) if you
  use it, and tmux (`brew install tmux`) for *Open in terminal* and the sign-in windows. Octopod looks for `claude` in `~/.local/bin`,
  `/opt/homebrew/bin` and `/usr/local/bin`, and for tmux in Homebrew's prefixes and `/usr/bin`.
- On the laptop: only ssh access to the Studio with keys. The Studio user's login shell
  must be POSIX-compatible (zsh, the macOS default, or bash; not fish), because the laptop
  runs short shell commands there over ssh (see [Security model](#security-model)).
- To build and test from source: Xcode 27 (Swift 6.2 or newer, macOS 26 SDK).

## Install

Download `Octopod-MAJOR.MINOR.PATCH.zip` from the latest
[GitHub Release](https://github.com/AnywaySolutionsSro/octopod/releases/latest),
unzip it and move **Octopod** to `/Applications` on each Mac. Optionally check the
download against `SHA256SUMS` from the same release:

```sh
cd ~/Downloads && shasum -a 256 -c SHA256SUMS --ignore-missing
```

The app is notarised, so macOS opens it after the usual "downloaded from the Internet"
confirmation. If macOS says it cannot verify the app, don't bypass the warning: delete the
copy and download it again.

### Updates

You install once; every later version arrives through the app's built-in updater
(Sparkle 2). It checks once a day, and **Octopod → Check for Updates…** checks right
away. An update installs only if its appcast and its archive both carry a valid EdDSA
signature from the project's release key; installing it restarts the app. On the Studio,
pending decisions survive the restart. See [docs/RELEASING.md](docs/RELEASING.md) for how
releases are built, signed and published.

## Roles

On first launch Octopod asks how this Mac takes part. You can change it later with
**Octopod → Change Role…**.

- **This Mac runs the sessions** (`both`): the Studio. It runs the host engine (sessions,
  rules, decisions) and the full window.
- **Connect to my Studio** (`client`): a laptop. It shows the same window and talks to the
  Studio's host over ssh. It runs no sessions of its own.

## Set up the Studio (role: both)

1. Open Octopod and choose **This Mac runs the sessions**.
2. Allow notifications when macOS asks.
3. The host registers itself as a login item, so it keeps running after a restart.

Only one instance can host from the same folder at a time. A second copy started on the
same Mac reports that Octopod is already hosting, and changes nothing.

The host keeps its state in `~/Library/Application Support/Octopod/`. The folder is
mode 0700 and holds `config.json`, the SQLite database, `bin/` (its copies of `mc-relay`
and of the session broker, `octopod-agentd-<build>`), and the control socket (`control.sock`, 0600).
Octopod installs no hooks of its own into the agents. On first run, `config.json` is
created with:

- `projectRoots`: `["~/code"]`. The git repositories directly inside these folders are the
  projects you can start sessions in.
- `claudePath` and `tmuxPath`: resolved once. Edit them if you move either tool.
- `codexPath`: the first `codex` found, when there is one. Sessions run the `claude` and
  `codex` these name, and the agent list in Settings asks those same programs.
- `ntfy`: a random topic, disabled. Set it up in Settings, not here (see below).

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
the host. Do not forward port 22 on your router. Octopod never listens on TCP; ssh
is the only way in.

## Set up the laptop (role: client)

1. Check that `ssh you@studio true` works without any prompt. Accept the host key once in
   Terminal first.
2. Open Octopod and choose **Connect to my Studio**.
3. Enter the Studio as `you@studio` and the host's control socket:
   `/Users/<you-on-the-studio>/Library/Application Support/Octopod/control.sock`.
   The path is filled in from the user name you type.

The laptop runs `ssh -T -o BatchMode=yes … -- you@studio "nc -U '<socket>'"`. A session
opened in a terminal (*Open in terminal*) attaches to its tmux window over the same kind of
ssh connection.

### Lock down the laptop's access (do this before using it away from home)

Out of the box the laptop uses your own SSH key, and that key is a full shell on the
Studio. **Settings › Security** replaces it with a key that can only open Octopod:

1. **On the laptop**, in Settings › Security: *Create Key* (an Ed25519 key in
   `~/Library/Application Support/AI Mission Control/ssh/`, used by nothing else), then
   *Fetch Host Key*, compare the fingerprint with the Studio
   (`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there) and press *It Matches*.
2. **On the Studio**, in Settings › Security › *Authorize a laptop*: paste the laptop's
   public key (*Copy Public Key* on the laptop) and press *Install on This Mac*. Or paste
   the laptop's *Copy Command* into Terminal on the Studio. Either adds one line to
   `~/.ssh/authorized_keys` (the old file is kept as `authorized_keys.mc-backup-<time>`):

   ```
   restrict,pty,command="'<host folder>/bin/mc-relay' --socket '<host folder>/control.sock' --key SHA256:<fingerprint>",from="100.64.0.0/10,fd7a:115c:a1e0::/48" ssh-ed25519 AAAA… ai-mission-control
   ```

3. **On the laptop**, turn on *Use only the app's key*. Then remove your personal key's
   line from the Studio's `authorized_keys` if the laptop no longer needs a shell there.

What the line does: `restrict` turns off port, agent and X11 forwarding, PTYs and
`~/.ssh/rc`; `command=` runs `mc-relay` whatever the client asks for; `pty` gives back the
terminal the live view needs (untick *Live terminal view* to leave it out); `from=` limits
the key to Tailscale's address ranges (add your home network, e.g. `192.168.1.0/24`, to
connect on Wi-Fi without Tailscale). `mc-relay` bridges the control socket, attaches
to one named session of the app's own tmux server, or forwards one connection to a live
session's dev-server port (below); it refuses everything else and never starts a shell. The laptop's ssh then runs with `-i <app key> -o IdentitiesOnly=yes -o
IdentityAgent=none`, trusts only the pinned host key (`StrictHostKeyChecking=yes` against
the app's own `known_hosts`), and refuses to connect at all if the key or the pin is gone.

- **App lock.** On the laptop the app locks with Touch ID (or your Mac's password) when it
  starts, when the Mac sleeps or wakes, and after 15 minutes without a key or click in
  it. Locked, the window and the menu bar show nothing of your sessions. Approving a
  dangerous request (one the rules always send to you) asks for Touch ID again; Settings
  can make that every approval, or never.
- **New devices.** The Studio records every device that connects through the relay
  (address, key fingerprint, when). The first time a device connects you are told on the
  Studio, on every connected client and by ntfy (the push names no address). Settings › Security on the Studio lists
  them, with the `authorized_keys` line to delete to revoke one.
- **Port forwarding** stays off in sshd for the app's key: OpenSSH's `permitopen` takes one
  port or `*`, never a range, and `127.0.0.1:*` would open every loopback service on the
  Studio. Opening a session's dev server instead goes *through* `mc-relay`: the laptop
  listens on 127.0.0.1 and runs `ssh … -- <studio> forward <port>` per connection; the
  relay asks the host whether `<port>` (1024 or above) is a port a live session's processes
  listen on right now, and only then connects to the Studio's loopback and carries the
  bytes (at most 32 forwards at once, 15 idle minutes each). Any other port is refused.
  Without the app's key, Open uses `ssh -N -L 127.0.0.1:…` with your own ssh setup.
  Ticking *Port forwarding* still adds `port-forwarding,permitopen="127.0.0.1:*",permitopen="[::1]:*"`
  for other tools, with the exposure above; prefer a second key with exact
  `permitopen="127.0.0.1:<port>"` entries.
- **Tailscale ACLs.** Also restrict the tailnet so only the laptop reaches the Studio's
  port 22, and leave key expiry on, so a stolen laptop can be cut off from the admin console.
- **Why a key file and not the Secure Enclave.** The connection is a background
  `ssh -o BatchMode=yes` that reconnects by itself on every wake. A Secure Enclave key
  (`ecdsa-sk` through `/usr/lib/ssh-keychain.dylib`) needs a CryptoTokenKit identity and a
  presence check per signature, and a passphrase would need an agent or an askpass helper
  holding it next to the key. The key file is 0600 in a 0700 folder under FileVault, and
  what limits a copy of it is the line above: no shell, no forwarding, your networks only.

If the Studio runs a newer Octopod whose protocol the laptop doesn't speak yet,
the laptop stops and says "Update Octopod on this Mac" instead of retrying.

## Phone push with ntfy (optional)

The host can send a short headline to [ntfy](https://ntfy.sh) when a decision is waiting.

1. On the Studio, open **Settings › Notifications › Phone push (ntfy)**, turn on
   **Push to my phone**, pick what to push under **Push for**, and press **Save**.
2. Install the ntfy app on your phone and subscribe to the **Topic** shown there, on the
   same **Server** (`https://ntfy.sh` unless you changed it).

The [user manual](docs/manual/notifications.md#phone-push-ntfy) has the details.

The topic is random (160 bits) and is the only secret: anyone who knows it can read your
headlines. Headlines carry only the project name and a short summary, at most 120 characters,
and never tool input or transcript text. You can set **Server** to a self-hosted ntfy (https).

### Approve from the phone (optional, off by default)

Settings → Notifications → "Approve from phone" on the Studio adds buttons to the push. The
phone is asked when no Mac is connected, or after 2 minutes unanswered.

- **How a tap reaches the Studio.** The button makes the phone POST a token to a second random
  topic on the same ntfy server; the Studio reads that topic over an outbound connection. No
  port is opened on the Studio.
- **What a button is.** A single-use token, valid for 10 minutes, signed with HMAC-SHA256 over
  the decision, the verdict, the expiry, a nonce and the SHA-256 of the exact command the push
  showed, so a button answers that command and no other. The 32-byte key is made on the Studio,
  kept in its Keychain and never sent anywhere. The Studio refuses anything unsigned, altered,
  expired, already used, issued before its last restart, or for a decision that is no longer
  waiting. Both topics are treated as public; only the signature counts.
- **What the phone may approve.** Only a plain test run the rules did not escalate: `npm test`,
  `pnpm test`, `yarn test`, `swift test`, `pytest`, `cargo test`, `go test` or `make test`,
  followed by nothing or by plain test names and relative paths. No options, no shell syntax
  of any kind, nothing absolute, no `..`. For those the push carries the command text, which
  the ntfy server can read. Everything else (every other command and tool) shows the project
  and tool only and offers Deny alone: open the laptop to approve. There is no setting that
  widens this.
- **What a leaked push topic means.** Whoever can read your pushes can press the buttons the
  Studio issued, so they could approve what the phone may approve (a test run), and deny
  anything. They cannot forge a button or move one to another command. Use a private or
  self-hosted ntfy server.
- **Audit.** A decision made this way is recorded as decided by "phone". Decided for you lists
  only what rules decided and what expired, so it does not show there.

## Security model

Octopod can approve actions in shells on your machine, so it is built as
security-critical software (spec §11a):

- **No network exposure.** Unix sockets only (0600, in a 0700 folder). The peer's uid is
  checked on every connection. There are no TCP listeners and no hosted relay. The laptop
  connects only through ssh: with your keys, or with the app's own restricted key (see
  "Lock down the laptop's access").
- **Hard rules are code, not prompts.** The always-escalate set (`git push`,
  `git reset --hard`, `git clean`, `rm -r`/`rm -f`, `sudo`, `ssh`/`scp`/`rsync`, uploading
  with `curl`, publishing, deploys, database migrations, and more) can only be allowed by your
  explicit decision. The rules see through wrappers, `bash -c`, chained commands and env
  tricks. Anything they cannot model is escalated, never allowed.
- **Reads are scoped.** Reading tools and read-only commands (`cat`, `head`, `tail`, `wc`,
  `grep`, `rg`, `find`, `ls`) are allowed without asking only inside the project, or under
  read-only toolchain folders (`/usr`, `/opt/homebrew`, Xcode, `~/.cargo/registry`, …).
  Reads of `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/Library/Keychains` and Octopod's own
  folder always ask. Paths are resolved (symlinks followed) and checked by file identity.
  Options that follow symlinks while recursing ask, and `grep` takes only a closed set of
  options. `git diff`, `git show` and `git log` are allowed only at the repository root,
  with revisions or paths inside the project (never `--no-index`, absolute paths or `..`).
- **Untrusted input everywhere.** Agent protocol lines, socket lines and config are decoded with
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
  terminal, with the session name validated and quoted. Messages reach a session's agent
  through its protocol, never as keystrokes.
- **Fail safe.** Any error, timeout or ambiguity in the decision path means no allow: the
  request stays unanswered, is denied, or expires. Nothing is ever allowed on error.
- **Privacy.** ntfy gets headlines only (with "Approve from phone" on, also the short commands
  it may approve). All data stays on the Studio.
- **Audit.** Every decision (by rule, by you, or by you from the phone) is recorded with who,
  what and why.

### Known residual risks

- **Allowed build and test commands run project code.** Rules allow commands such as
  `swift test`, `npm test`, `go test`, `cargo build` and `make test` without asking, and
  these run whatever the project defines. A malicious or prompt-injected change to a test,
  build script or `package.json` therefore runs with your user's rights without a prompt.
  Only use Octopod on repositories you trust. The recommended next step is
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
- **First run in a new project.** An agent asks whether you trust a folder it has not seen.
  Trusting lets the folder's own hooks and MCP servers run outside Octopod's approvals, so
  Octopod never answers for you: you answer in a terminal (*Open in terminal*). Until you
  trust it, a Codex session there reads only and asks before every change.
- Anyone with your ssh key or a shell as your user on the Studio can approve requests. The
  app's own key narrows this to "can drive Octopod from your networks", which is
  still a lot: whoever holds it can start sessions and approve their requests, so revoke a
  lost laptop's line at once. The app lock is a barrier in the app, not encryption: it stops
  someone at your unlocked laptop, not someone who can read your files.
- **The live terminal is a tmux client.** With `pty` on the app key's line, whoever holds
  the key can attach to a session opened in a terminal and type into it, which includes whatever the agent
  lets a keyboard do (Claude Code's `!` shell mode, for one). The app's tmux server runs
  with no prefix key and no key bindings (it does not load your `~/.tmux.conf`), so tmux
  itself offers an attached client nothing else: no command prompt, no new window. A server
  started by an earlier build is locked when the next session starts. Leave *Live terminal
  view* unticked for a key that should only ever send approvals and text.

## Development

Building from source needs Xcode 27. A source build is ad hoc signed and is not
notarised; build it only from source you have read.

```sh
scripts/install.sh --local             # the gate, then build, sign ad hoc and copy to /Applications
scripts/install.sh --to you@laptop     # the same app pushed to a laptop over ssh (rsync)
scripts/check.sh        # the merge gate: build, 100% coverage, no debug output in Sources/
MC_SKIP_CHECK=1 scripts/build-app.sh   # fast local bundle without the gate (loud warning)
scripts/build-app.sh    # the gate, then build/Octopod.app
scripts/e2e.sh          # end-to-end test of the built bundle
```

`scripts/e2e.sh` starts the bundle's binary headless (`Octopod --host-only`) with a
temporary `MC_HOST_ROOT`, a temporary home and a private tmux server (`MC_TMUX_SERVER`,
honoured only with `--host-only`). Two stand-ins replay recorded conversations with
`scripts/fake-agent.py` as `claude` and `codex`; no real agent runs. The script drives the
control socket with `nc -U` JSON lines and checks that the installed `mc-relay` bridges the
control socket and refuses a shell command, a forward of a port no session owns and a
forward of port 22, that the control socket answers (`hello` → snapshot, the configured
project, an unknown session refused), that no file of the old terminal engine is in the
host folder, and that the bundle holds only `Octopod`, `mc-relay` and `octopod-agentd`.
Then it runs sessions: a Claude tool use the rules allow, that conversation opened in a
terminal and returned, and a Codex turn whose first command the user allows and whose
second the user denies with a message, with the host restarted while the turn waits and
the session's agent kept by its broker. It needs `tmux`, `jq`, `nc`, `git`, `curl` and
`python3`. It never touches your real host folder, your home or your own tmux servers, and
it removes everything it creates, including every broker it started.

`OCTOPOD_LIVE=1 scripts/live-smoke.sh` runs one real Claude turn (Haiku) and one real
Codex read-only turn on your subscriptions, and checks that your Claude and Codex user
config files are unchanged. It is never part of the gate.
