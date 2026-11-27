# Mission Control

Mission Control runs Claude Code sessions in tmux on a Mac Studio and lets you answer
their permission prompts from a native macOS app, on the Studio itself or from a laptop
over ssh. Safe, routine requests (reading files, editing inside the project, running tests)
are allowed by deterministic rules. Everything else waits for you. Risky commands such as
`git push`, `rm -rf` and `sudo` always need an explicit decision from you.

It is a proof of concept: one SwiftPM package, ad hoc signed, built and installed with the
scripts below.

## Requirements

- macOS 26 on Apple silicon, with the Swift 6.2 toolchain (Xcode or the command line tools).
- On the Studio: [Claude Code](https://code.claude.com) (`claude`) and tmux
  (`brew install tmux`). Mission Control looks for `claude` in `~/.local/bin`,
  `/opt/homebrew/bin` and `/usr/local/bin`, and for tmux in Homebrew's prefixes and `/usr/bin`.
- On the laptop: only ssh access to the Studio with keys.

## Install on the Studio (role: both)

```sh
scripts/install.sh --local
```

This runs the full test gate (`scripts/check.sh`), builds `build/Mission Control.app`, signs
it ad hoc and copies it to `/Applications`, or to `~/Applications` when `/Applications` is
not writable. The script prints where it installed the app.

1. Open Mission Control and choose **This Mac runs the sessions**. That is the `both` role:
   the host engine plus the full window on this Mac.
2. Allow notifications when macOS asks.
3. The host registers itself as a login item, so it keeps running after a restart.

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

## Install on the laptop (role: client)

Build on the Studio and push the app to the laptop over ssh:

```sh
scripts/install.sh --to you@laptop
```

The host is validated like the app's `HostAddress`: `host` or `user@host`, using letters,
digits, `.`, `_` and `-`, and never starting with `-`. The app is copied with
`rsync -a --delete -e ssh` into `~/Applications` on the laptop, so no sudo is needed. You
can pass `--local` and `--to` together.

On the laptop:

1. Check that `ssh you@studio true` works without any prompt. Accept the host key once in
   Terminal first.
2. Open `~/Applications/Mission Control.app` and choose **Connect to my Studio**.
3. Enter the Studio as `you@studio` and the host's control socket:
   `/Users/<you-on-the-studio>/Library/Application Support/MissionControl/control.sock`.
   The path is filled in from the user name you type.

The laptop runs `ssh -T -o BatchMode=yes … -- you@studio "nc -U '<socket>'"`. The live
terminal view attaches to the session's tmux pane over the same kind of ssh connection.

## Phone push with ntfy (optional)

The host can send a short headline to [ntfy](https://ntfy.sh) when a decision is waiting.

1. In `~/Library/Application Support/MissionControl/config.json` on the Studio, set
   `"enabled": true` under `ntfy`, then restart the app.
2. Install the ntfy app on your phone and subscribe to the `topic` shown in `config.json`
   (on server `https://ntfy.sh`, unless you changed `server`).

The topic is random (160 bits) and is the only secret: anyone who knows it can read your
headlines. Headlines carry only the project name and a short summary, at most 120 characters,
and never tool input or transcript text. You can point `server` at a self-hosted ntfy (https).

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
- **Untrusted input everywhere.** Hook payloads, socket lines and config are decoded with
  strict `Codable` and capped at 1 MiB per line. Commands, paths and diffs are shown as plain
  text with control and escape sequences stripped, never as Markdown or HTML.
- **Safe process handling.** tmux, ssh and git run with argument arrays, never shell strings.
  The only remote command string is the fixed `nc -U '<socket>'`. Text sent to sessions is
  passed literally.
- **Fail safe.** Any error, timeout or ambiguity in the decision path means no decision. Claude
  then shows its normal prompt in the terminal. Nothing is ever allowed on error.
- **Privacy.** ntfy gets headlines only. All data stays on the Studio.
- **Audit.** Every decision (by rule or by you) is recorded with who, what and why.

### Known residual risks

- **Allowed build and test commands run project code.** Rules allow commands such as
  `swift test`, `npm test`, `go test`, `cargo build` and `make test` without asking, and
  these run whatever the project defines. A malicious or prompt-injected change to a test,
  build script or `package.json` therefore runs with your user's rights without a prompt.
  Only use Mission Control on repositories you trust. The recommended next step is
  sandboxed workers: run sessions in a restricted macOS sandbox or a separate user or VM.
- **Edits inside the project are allowed.** Writes outside the project root and to control
  files are escalated. Writes inside the project are not, so a later allowed build can run
  code the agent just wrote.
- **First run in a new project.** Claude Code asks whether you trust the folder before
  anything else (default answer: *No, exit*). Answer it in the session's live terminal.
- **Ad hoc signing.** The app is not notarized. Build it yourself from source you have read.
- Anyone with your ssh key or a shell as your user on the Studio can approve requests.

## Development

```sh
scripts/check.sh        # the merge gate: build, 100% coverage, no debug output in Sources/
MC_SKIP_CHECK=1 scripts/build-app.sh   # fast local bundle without the gate (loud warning)
scripts/build-app.sh    # the gate, then build/Mission Control.app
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
