# Security model

**The security policy is [SECURITY.md](../../SECURITY.md).** It states the boundary Octopod defends, what each control promises and does not promise, what is in scope, and how to report a vulnerability. This page does not repeat it.

This page is a map for people who change the code: where each control lives, and which invariants a change must keep.

## The boundary

SECURITY.md defines it: the user's macOS account on each Mac. Read "What the controls do and do not promise" there before changing any file listed below.

## Where each control lives

| Control | Code | Page |
|---|---|---|
| Only this user reaches the sockets | `UnixSocketServer` (0600 socket, 0700 folder, peer uid check), `HostPaths.prepare` | [architecture.md](architecture.md) |
| Deterministic allow and escalate rules | `Sources/MCCore/` | [rules-and-decisions.md](rules-and-decisions.md) |
| No allow on error; an allow only for what was shown, once, to the session that asked | `HostEngine+Approvals.swift`, `ApprovalBroker`, `PendingApprovals` | [rules-and-decisions.md](rules-and-decisions.md) |
| Audit trail | Triggers in `Migrations` | [store.md](store.md) |
| The app's restricted SSH key | `Sources/MCAccess/`, `Sources/MCRelayKit/`, `SSHIdentity` | [architecture.md](architecture.md#ssh-and-tailscale) |
| Who is connecting | `RelayPeerCheck`, `HostEngine+Clients.swift`, `NewDeviceLimiter` | [presence-and-phone.md](presence-and-phone.md) |
| Proof of presence | `PresenceGate`, `HostEngine+Presence.swift`, `PresenceKeyStore` | [presence-and-phone.md](presence-and-phone.md) |
| App lock | `AppLock` | [presence-and-phone.md](presence-and-phone.md#app-lock) |
| Phone approvals | `PhoneApprovals`, `PhoneTokenSigner`, `PhoneScope` | [presence-and-phone.md](presence-and-phone.md#approve-from-phone) |
| Trust questions are the user's | `HostEngine+Trust.swift`, `DialogWatcher` | [rules-and-decisions.md](rules-and-decisions.md#trust-questions) |
| tmux clients cannot run commands | `TmuxLockdown` | [session-engine-tmux.md](session-engine-tmux.md#lockdown) |
| Git never runs a repository's programs or reads outside it | `HardenedGit`, `GitInstall` (the sandbox profile), `GitHardening`, `GitConfirmations` | [git-and-review.md](git-and-review.md#hardening) |
| Files served to a client stay in scope | `ArtifactScope`, `ReviewFileReader`, `PathGuard`, `SensitiveNames` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md), [git-and-review.md](git-and-review.md) |
| Uploads are checked and re-encoded | `AttachmentService`, `AttachmentImage` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md#attachments) |
| Only a live session's port is forwarded | `PortWatcher.authorize`, `RelayForward` | [artifacts-attachments-ports.md](artifacts-attachments-ports.md#ports) |
| The supervisor only reads and proposes | `SupervisorTool.Handler`, `SupervisorAppAccess`, `UntrustedFence` | [supervisor.md](supervisor.md) |
| Housekeeping removes only what the host calls safe | `LeftoverScanner`, `DiskScope` | [health-and-housekeeping.md](health-and-housekeeping.md) |
| Signed updates only | `UpdateConfiguration`, `SparkleDelegate` | [updates.md](updates.md) |
| Logs carry no secrets | `LogRedaction`, `HostEngine+Logging.swift` | [resilience.md](resilience.md#logging) |
| Only this user's host reaches a session's broker, and a broker is started without a secret in its arguments | `BrokerServer`, `BrokerChannel.connect`, `BrokerLauncher`, `BrokerScanner` | [session-broker.md](session-broker.md#the-hosts-side) |

## Where secrets are kept

No secret is in the repository, in a log line or in a message to a client.

| Secret | Kept in | Code |
|---|---|---|
| The supervisor's Anthropic API key | The Studio user's Keychain. Read per run, sent only as a request header | `KeychainAPIKeyStore` |
| The phone-approval signing secret | The Studio user's login Keychain | `KeychainSecretStore` |
| The laptop's SSH private key | A 0600 file in a 0700 folder on the laptop, no passphrase | `AppKeyStore` |
| The laptop's approval key | The Secure Enclave. The file holds only the wrapped blob | `PresenceKeyStore` |
| The agents' own logins | Wherever `claude` and `codex` keep them. The host never reads them | |

The ntfy topics are in `config.json` (mode 0600). SECURITY.md treats both topics as public.

`Tests/` never reads any of these. See [testing.md](testing.md#safety-rules-for-tests).

## Invariants to keep when changing code

Each of these is true of the code today. A change that breaks one is a security change and needs to be called out in review.

### Decisions

- Only a rule's `.allow` or an explicit user decision allows. Every error path yields no decision.
- A record whose detail was cut (`detailTruncated`) is never offered for approval.
- The first decision wins. A resolved record never changes.
- A question is answered, never approved. The phone never answers one.
- `HostEngine.handle` calls `presenceRefusal` before anything else.
- The supervisor never decides. `propose_decision_review` returns a request's id, a suggestion and a reason; the client draws its own record in the Inbox's `DecisionCard`, and only the user's click on it calls `AppModel.decide`. The tool refuses to suggest `allow` unless `DecisionReviewTools.mayAllow` holds: pending, `ruleReason == HostEngine.undecidedReason`, not secret-related, not truncated, and no question, plan or form. See [supervisor.md](supervisor.md#decision-review-tools).
- The supervisor never controls a session. `propose_session_control` returns a session id, one of five controls (interrupt, compact, model or effort, stop a task, resume; none widens what the session may do) and a reason, checked against the session's live state; a session in a terminal is refused. Only the user's click on `SessionControlCard` sends, once, through the session's own intent, after `AppModel.controlAvailability` checks the state again; with a current host the client sends only `recordProposalControl`, and the host claims the card once across clients and runs the stored control through `handle`, with every check of the control's own request. A model or effort change shows the current and the proposed model and effort, and no grant ever covers it (`GrantGate` admits interrupt and compact only). See [supervisor.md](supervisor.md#session-control-tools).

### Input from a client

- A client never names a directory. Sessions start only in a scanned project matched exactly. Git targets are resolved on the host.
- An artifact is named by an id from the session's own listing.
- Every `ClientMessage` field that reaches a command line is validated first: `HostAddress`, `BranchName.isSafe`, `SessionTitle.check`, `ModelCatalog.validate`, `HostEngine.checkPrompt`.

### Input from an agent, a repository or the network

- Hook payloads, transcripts, git output, GitHub data and tool results are untrusted. They are sanitised and bounded before they are stored, shown, logged or sent to a model.
- Text that goes to the model is fenced with `UntrustedFence`.
- A path from an agent is accepted only under the root it may write, by path and by file identity.
- **Sign-in links from a session** (`Sources/MCHost/Ports/HostEngine+SignIn.swift`) are read from the agent's streamed text, its replies and its tool calls' one-line summaries, never from a tool's output. The host offers only an `https` page whose `redirect_uri` is `http` on loopback, and only while the session listens on that port; the client checks the link again and opens nothing without a click. Residual risk: the agent's own words can carry a link a web page or a file put in front of it, and its page host is not checked, so a page that looks like a sign-in but is not one can be offered while the session listens on that port (for example a dev server). The card names the page's site, and the user decides.
- **Claude's sign-in terminal** (`openSignInTerminal`, and `beginLogin` for Claude) needs a presence proof from a laptop (`PresenceStatement.signIn`), like opening a session in a terminal.
- **Codex's own sign-in page** is passed on only when it is on `auth.openai.com` (`HostEngine.isCodexLoginPage`).
- **Forwarding the Codex sign-in's callback.** `PortWatcher.authorize` (what `mc-relay`'s `authorizeForward` asks) allows a port a session listens on, and one more: while a Codex sign-in this host started is under way, exactly the loopback callback port in the page the host itself received from Codex (`LoginCoordinator.setCallback`, `HostEngine.loginCallbacks`), and only when a fresh scan finds that sign-in's own process (`scanRoots(of: codexLoginOwner)`) listening on it. Another program on the port, any other port, and the same port before the sign-in or after it completes, is cancelled or times out are refused. As for sessions, a forward already authorized keeps its lease until its connection ends.

### Processes

- Every external process is started with an argument array, never a shell string.
- Where a shell reads text anyway, the text is fixed or built from checked parts:
  - the remote command ssh sends (`nc -U '<socket>'`, the tmux attach command), quoted by `ShellQuote`;
  - the hook command in a session's settings, which the agent runs through a shell: the binary path is single-quoted and the arguments are fixed;
  - `LoginShellPath`'s fixed script.
- A prompt always follows `--`, so it can never be read as an option.
- Every process has a deadline and an output cap (`SystemProcessRunner`).
- **Suggested updates** (`Sources/MCHost/Initiative/UpdateRunner.swift`). After the user's click (and from a laptop a presence proof), the host may run exactly one of: `<brew> upgrade --formula <name>`, `<npm> install -g <name>@<version>`, `<pnpm> add -g <name>@<version>`, `<python3> -E -m pip install --user --upgrade <name>==<version>`, from the tool's fixed path (`ToolLocator`). The name and version come from a fresh run of the check, each passing `PackageName.parse` / `PackageVersion.parse`; the version must be exact; names that a tool could read as a file are refused; the agent CLIs are never updated here. The command is built by the host (`UpdatePlan`) and must equal the one the card showed. Casks and macOS updates are never run. One at a time, 15 minutes, own process group, the checks' fixed environment and folder, no shell, no `sudo`. **Open Software Update** runs only `/usr/bin/open x-apple.systempreferences:com.apple.Software-Update-Settings.extension`.
  - What the click allows is wider than the argument array: an update downloads and runs the package's own install code from the network, as the user. That includes npm and pnpm lifecycle scripts, building a pip source distribution, a Homebrew formula's Ruby and its tap, and the same for every dependency. Octopod bounds which command runs, not what the package does.
  - The user's own configuration of each tool applies, because `HOME` is the user's: `~/.npmrc`, `pip.conf` (`~/.config/pip/` and `~/Library/Application Support/pip/`), `~/.homebrew/brew.env` and the like. Registry, index and tap settings there decide where packages come from. A project's own files never apply: the working folder is the checks' private folder, emptied before each update.
- `mc-relay` compares the client's text. It never executes it.
- A broker gets the agent's environment as its own environment, scrubbed (`AgentEnvironment.scrubbed`), never as arguments. `BrokerLauncher.launch` refuses agent arguments that hold a credential.
- A session's folder is called dead, and so may be deleted and its agent reaped, only when nobody listens on its socket and no process holds its lock (`BrokerScanner`, and the same test in `BrokerTransport`). What cannot be judged is `unreachable` and is shown to the user; nothing is stopped for it. What a `meta.json` or a journal says is never run.
- A `BrokerTransport` stream that ends without `exited` says nothing about the agent. The host never starts a second agent for that session by itself.

### Files

- The host folder and everything private in it is 0700 or 0600, checked before use, never loosened.
- Files are opened with `O_NOFOLLOW` where a link could be planted.
- The host never modifies the user's agent configuration under `~/.claude` or `~/.codex`. It reads transcripts and rollouts there.
- The supervisor's doctor reads agent configuration (`~/.claude/settings.json`, `~/.codex/config.toml`, `~/.codex/hooks.json`, a project's `.claude/` and `.mcp.json`, hook scripts) for the model, and only through `AgentConfigRoots` and `ConfigRedactor` (`Sources/MCHost/Doctor/`):
  - a config file is shown as an outline whose values come from a per-target allowlist. No allowlist holds an environment, a header, an argument, a URL or a credential helper. A permission rule shows its tool and first word only, and the status line's command its first word;
  - the commands of hooks and MCP servers are on the allowlist and are free text. They, hook scripts and the project's ordinary files pass a filter that redacts what is shaped like a secret (see Known gaps);
  - a project's `.mcp.json`, and every file below its `.claude` that is not a script or Markdown, read as a file shows keys and structure only;
  - a search in a doctor run shows a hit only when the searched text survives redaction, so it cannot confirm a hidden value;
  - `~/.codex/auth.json`, `~/.claude/.credentials.json`, keychains, any name holding `auth`, `credential`, `token` or `secret`, anything `SensitiveNames` refuses and anything outside the home and the attached project are never opened, by the path as written and by where it leads;
  - `~/.claude.json` is never shown: only MCP server names and the project's trust flag are taken from it. It and the shells' startup files are never read as hook scripts;
  - the home folder is given to `SupervisorService` by `HostRuntime`; nothing in the supervisor looks one up;
  - nothing is written. See [supervisor.md](supervisor.md#doctor-tools).
- **A hook test runs the user's own hook as the user** (`runHookTest`, spec §15.3, ruling R25). It is not a sandbox, and the card says so. What limits it:
  - it runs only after the user's click on a card that showed the command (redacted), its config file and the whole sample, with a presence proof from a laptop that signs that content (`PresenceStatement.hookTest(messageId:agent:event:source:command:sample:projectFile:)`, rebuilt by the host from what it stored);
  - the click names only the message. The host stores the command redacted and finds the hook again in the config at the click: exactly one hook of that event, in that file, that reads the same once redacted. It runs that hook's real command, which never leaves the host. The model names a hook by index, never a command. Each test runs once;
  - a project's hook is tested only while the agent trusts the project (Claude Code's flag in `~/.claude.json`, Codex's `trust_level`), and its card says the command comes from the project's files;
  - `/bin/sh -c <command>` with the sample on stdin, its `cwd` set to the run folder, in a new empty folder under the host's folder (`HostPaths.hookTestsDir`) that is removed afterwards, never in a project. A sample may name relative paths only: no absolute path in any key or string (also inside a command or a flag), no `file:`, `~`, `$` or `..`, so nothing planted ahead of time under `/tmp` or elsewhere can be named; its top-level `cwd` is replaced by the run folder;
  - the environment is the agents' (`AgentEnvironment.scrubbed`): a denylist of API keys and agent variables, so `SSH_AUTH_SOCK` and other token variables of the app's environment pass, as in a real session;
  - anything still in its process group is killed at 10 s and when the shell exits; a descendant that left the group is not stopped;
  - its output reaches the model only cleaned, redacted line by line (`ConfigRedactor.redact`) and cut to 8 KiB a stream, inside the fence. The result's command is the redacted one.
  - only the app's entry point passes the real runner (`SpawnedHookProcess`); the engine has no default, and tests pass fakes.
  See [supervisor.md](supervisor.md#hook-tests).
- The one write to `~/.ssh/authorized_keys` happens when the user presses the install button on the Studio (`AuthorizedKeysInstaller`), after a backup.

### The network

- The host opens no TCP listener.
- The host's outbound connections are: the Anthropic API for the supervisor (`AnthropicClient`), the user's ntfy server (`NtfyNotifier`, `NtfySubscriber`), whatever the user's own `git` and `gh` reach, and the update feed (Sparkle).
- The laptop's outbound connections are ssh to the Studio, `ssh-keyscan` when the user pins the host key, and the update feed.
- The laptop listens only on 127.0.0.1, for port forwards it opened (`LoopbackListener`).

## Security-sensitive changes

The working agreement asks for security first. When a change touches any of these, review it against SECURITY.md and update that file if a promise changes:

- `Sources/MCCore/Policy.swift` and the rules engine;
- the decision flow and `PresenceGate`;
- `Sources/MCRelayKit/` and `AuthorizedKeyLine`;
- `PhoneScope` and `PhoneTokenSigner`;
- `GitHardening`, `HardenedGit` and `GitInstall` (and any new code that would start git another way);
- `ArtifactScope`, `ReviewFileReader`, `ProjectFiles`, `SensitiveNames`;
- `AgentConfigRoots`, `ConfigTarget.shownKeyPaths`, `ConfigRedactor`, `TomlOutline` and `HookCatalog.readableScript` (what of the agents' config reaches the model);
- `UpdateConfiguration` and `Resources/Info.plist`;
- `.github/workflows/` and `scripts/release.sh`, `scripts/sign-app.sh`.

## Known gaps

- **Redaction by shape.** The doctor's second filter (`ConfigRedactor.redactLine`) guesses. What is shown as free text depends on it alone: the `command` of a hook and of an MCP server in a config file, a hook script, and an ordinary file of the project read in a doctor run. A secret there under a name the filter does not know, and with no known shape (a short password as a plain argument, for example), is sent to the model as it is. Other config values do not depend on it: environments, headers and arguments are never shown, permission rules and the status line show their first word, and agent config read as a file shows keys only.
- **Project paths.** The outline of `~/.codex/config.toml` keeps table headers, so the paths of the projects Codex trusts reach the model.
- **A remote push** runs the user's own ssh and credential helpers unsandboxed. Nothing of the repository's config reaches it.
- **Sub-second edits.** An edit made in the same second as git's last index refresh, with its mtime put back, is invisible to git. A worktree holding only such an edit could be removed as clean.

Every other git the host starts on this Mac, and GitHub's `gh` with every git it starts, runs in a sandbox that lets it start only git's own programs (for gh, also itself and the keychain's `security`).

See [git-and-review.md](git-and-review.md#what-is-not-closed).

## Reporting

Do not open a public issue for a vulnerability. Follow "Reporting a vulnerability" in [SECURITY.md](../../SECURITY.md).
