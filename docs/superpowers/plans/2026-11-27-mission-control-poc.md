# Mission Control POC (Step 1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A native Swift app that, in host mode on the Mac Studio, runs Claude Code sessions in tmux, holds their permission prompts, auto-handles obvious ones by hard rules, and, in client mode on the laptop, shows an inbox to approve/deny, a sessions board, a native live terminal, and a start-session form, with headline-only ntfy phone push.

**Architecture:** One SwiftPM package. Behaviour lives in library targets: `MCProtocol`, `MCSocket`, `MCCore`, `MCHost`, `MCHookKit`, `MCClient`, `MCUI`. There are two thin executables: `MissionControl` (the SwiftUI app, both roles) and `mc-hook` (the command hook). The host exposes a Unix-socket JSON-lines control API, and the client reaches it via `ssh <host> nc -U <socket>`. Claude hooks run `mc-hook`, which relays to a second Unix socket and blocks for the decision.

**Tech Stack:** Swift 6.4, SwiftUI (macOS 26+, Liquid Glass), Swift Testing, system `SQLite3`, SwiftTerm, pointfreeco/swift-snapshot-testing, tmux 3.x, OpenSSH, ntfy.sh.

**Spec:** `docs/superpowers/specs/2026-11-27-mission-control-design.md` (read §5, §6, §6a, §10, §11, §11a before any task).

## Global Constraints

- Platform floor: macOS 26, arm64. Swift language mode 6 (strict concurrency).
- **100% coverage** (lines, functions, regions, branches) for every target except the `@main` file `Sources/MissionControl/MissionControlApp.swift` (≤ 30 lines, wiring only). Gate: `scripts/check.sh`.
- TDD: every behaviour starts as a failing test.
- Dependencies limited to SwiftTerm and swift-snapshot-testing, pinned exact versions in `Package.resolved` (committed).
- No TCP listeners anywhere. Sockets live in `~/Library/Application Support/MissionControl/` (dir 0700). Sockets are 0600, and peer uid is checked with `getpeereid` against `getuid()`.
- Every external process is invoked with an argument array (`Process.executableURL` + `arguments`), never through a shell string. The only remote command string is the fixed `nc -U <socket>`, with the path single-quoted by `ShellQuote.quote`.
- Every input crossing a boundary (hook stdin, socket lines, settings) is decoded with strict `Codable` and size-capped at 1 MiB per line.
- **Fail safe:** any error in the decision path results in no decision (Claude shows its normal prompt). Never auto-allow on error.
- Hard-rule escalations can never be allowed by anything other than an explicit user decision.
- ntfy payloads: headline only, ≤ 120 chars, control characters stripped, never tool input or transcript text.
- Untrusted text (tool input, commands, paths) is rendered as plain `Text`, never as Markdown/HTML. ANSI/control sequences are stripped outside the terminal view.
- Socket names and paths: control socket `control.sock`, hook socket `hook.sock`. tmux server name `mission-control`. Hook timeout `86400` seconds.
- Env vars passed to workers: `MC_SESSION_ID`, `MC_HOOK_SOCKET`.
- Each task: code review + security review before merge (subagent-driven flow). CRITICAL/HIGH block.
- UI must meet spec §6a (sleek, fast, keyboard-first). Load the `liquid-glass-design` and `swiftui-patterns` skills for UI tasks.

## Review Focus

1. **The host is not running, or restarts while a hook waits.** `mc-hook` must retry the connection and re-send the same `requestId`. If it never reaches the host, Claude's normal prompt must appear, never a deny or an allow. Owner: Task 5.
2. **Evasion of escalate rules:** `bash -c "git push"`, `/usr/bin/git push`, `"git" push`, `FOO=1 git push`, `sudo git push`, `ls; git push`, `$(echo git) push`, a newline-separated push, `git -C x push`. Each must escalate, never allow. Owner: Task 2.
3. **The laptop sleeps mid-decision and reconnects.** No decision may be lost or duplicated: replay from the cursor. Deciding an already-resolved decision is a no-op that returns the resolved record. Owners: Tasks 3, 7, 9.
4. **Hostile content in a tool input:** ANSI escapes, 5 MB payloads, RTL override characters, or Markdown links in a card or ntfy headline. These must render inert, truncated and plain. Owners: Tasks 1, 6, 8.
5. **Two clients decide the same decision at once** (the Studio window and the laptop). The first wins, and the second receives `decisionResolved` with the winner's verdict. Owner: Task 9.

## Execution order and parallelism

```
Task 0 (spike, no Xcode needed) ─┐
Task 1 (scaffold + protocol) ────┼─► parallel: Task 2, 3, 4, 5, 6, 7, 8  (separate worktrees)
                                 └─► Task 9 (host engine; needs 2-6) ─► Task 10 (app; needs 7-9) ─► Task 11 (package + E2E)
```

Tasks 2–8 touch disjoint directories and can run concurrently (Task 7's local-socket step waits for Task 5), one subagent per worktree, merged in numeric order. Tasks 0 and 8's visual-direction work can start before Xcode exists. Every other task needs Xcode for `swift test`.

---

### Task 0: Spike — verify Claude Code hook behaviour

Throwaway; no tests. It answers what Tasks 4, 5 and 9 rely on.

**Files:**
- Create: `docs/notes/hook-behaviour.md`

- [ ] **Step 1:** In a scratch dir, write a settings JSON registering a `PermissionRequest` command hook (a shell script that logs stdin to a file, sleeps N seconds, then prints a decision). Run `claude --settings <file>` in tmux and trigger a Bash tool call that requires permission.
- [ ] **Step 2:** Record and write up in `hook-behaviour.md`:
  - the exact stdin JSON (field names: `session_id`, `transcript_path`, `cwd`, `tool_name`, `tool_input`, `requestId`?, `permission_suggestions`?);
  - the exact stdout shape that allows and that denies with a message;
  - what happens with empty stdout and exit 0 (the expected outcome is the normal prompt);
  - what happens when the hook exceeds its `timeout` (test with `timeout: 5`);
  - whether env set via `tmux new-session -e` reaches the hook;
  - stdin samples for `Notification` (`idle_prompt` and the others) and for `Stop`.
- [ ] **Step 3:** If the timeout result is anything other than the normal prompt, add a note at the top of the file and flag it to the user before Task 5.
- [ ] **Step 4:** Commit: `docs: record Claude Code hook behaviour`.

### Task 1: Scaffold, check gate, protocol types

**Files:**
- Create: `Package.swift`, `.gitignore`, `scripts/check.sh`, `scripts/coverage.sh`
- Create: `Sources/MCProtocol/{JSONValue,LineCodec,Models,Messages,TextSanitizer,ShellQuote}.swift`
- Test: `Tests/MCProtocolTests/*.swift`

**Interfaces (Produces):**
- `public enum JSONValue: Codable, Sendable, Hashable { case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue]) }` plus `subscript(key: String) -> JSONValue?` and `var stringValue: String?`.
- `public enum LineCodec { static let maxLineBytes = 1_048_576; static func encode<T: Encodable>(_: T) throws -> Data /* JSON + "\n" */; static func decode<T: Decodable>(_: T.Type, from line: Data) throws -> T }`. ISO-8601 dates; throws `LineCodecError.tooLarge` above the cap.
- `public enum SessionStatus: String, Codable, Sendable { working, waitingOnMe, idle, done, errored }`
- `public struct SessionInfo: Codable, Sendable, Identifiable, Hashable { id: String; name: String; projectPath: String; status: SessionStatus; lastActivity: Date; task: String? }`
- `public enum Verdict: String, Codable, Sendable { allow, deny }`
- `public enum DecisionStatus: String, Codable, Sendable { pending, allowed, denied, expired }`
- `public enum DecidedBy: Codable, Sendable, Hashable { case rule(String), user }`
- `public struct DecisionRecord: Codable, Sendable, Identifiable, Hashable { id: UUID; sessionId: String; requestId: String; toolName: String; headline: String; detail: String; status: DecisionStatus; decidedBy: DecidedBy?; reason: String?; createdAt: Date; decidedAt: Date? }`
- `public struct ProjectInfo: Codable, Sendable, Hashable { name: String; path: String }`
- `public enum HookKind: String, Codable, Sendable { permissionRequest, notification, stop, stopFailure }`
- `public struct HookEnvelope: Codable, Sendable { kind: HookKind; sessionId: String /* MC_SESSION_ID */; requestId: UUID /* generated by mc-hook per invocation */; payload: JSONValue }`
- `public struct HookReply: Codable, Sendable { verdict: Verdict?; message: String? }`, where `nil` verdict means "no decision".
- `public enum HostEvent: Codable, Sendable { case snapshot(sessions: [SessionInfo], pending: [DecisionRecord]), sessionUpdated(SessionInfo), sessionRemoved(id: String), decisionCreated(DecisionRecord), decisionResolved(DecisionRecord) }`
- `public enum ClientMessage: Codable, Sendable { case hello(cursor: Int64?), decide(id: UUID, verdict: Verdict, message: String?), startSession(projectPath: String, prompt: String?), sendText(sessionId: String, text: String), interrupt(sessionId: String), retire(sessionId: String), listProjects }`
- `public enum ServerMessage: Codable, Sendable { case event(seq: Int64, HostEvent), projects([ProjectInfo]), error(String) }`
- `public enum TextSanitizer { static func plain(_ s: String, maxLength: Int) -> String }`: strips C0/C1 controls, ANSI CSI/OSC sequences and bidi override/isolate scalars (U+202A–U+202E, U+2066–U+2069); collapses whitespace runs; truncates with `…`.
- `public enum ShellQuote { static func quote(_ s: String) -> String }`: POSIX single-quote with `'\''`.

Steps:
- [ ] **Step 1:** Create `Package.swift`.
  - Targets: libraries `MCProtocol`, `MCSocket` (depends on MCProtocol; used by MCHost, MCHookKit, MCClient), `MCCore`, `MCHost`, `MCHookKit`, `MCClient`, `MCUI`; executables `MissionControl` and `mc-hook`; a test target per library.
  - Platform `.macOS("26.0")`.
  - Dependencies: SwiftTerm and swift-snapshot-testing at exact current versions.
  - Each other library starts with one placeholder file so the package builds.
- [ ] **Step 2: `scripts/coverage.sh`.**
  - Runs `swift test --enable-code-coverage --parallel`.
  - Then `xcrun llvm-cov report <test binary> -instr-profile <profdata> -show-branch-summary -ignore-filename-regex '(\.build|Tests|MissionControlApp\.swift)'`.
  - Exits 1 unless every TOTAL column is 100.00%.
- [ ] **Step 3: `scripts/check.sh`.** Runs `swift build`, then `scripts/coverage.sh`, then fails on any `print(` or `TODO` in `Sources/`.
- [ ] **Step 4: Write failing tests.**
  - Round-trip every `ClientMessage`, `ServerMessage` and `HostEvent` case through `LineCodec`.
  - `LineCodec` rejects 1 MiB + 1 byte with `.tooLarge`, and rejects unknown enum tags.
  - `TextSanitizer.plain("\u{1B}[31mred\u{1B}[0m\u{202E}evil\nx", maxLength: 8) == "redevil …"`. Pin the exact expected output in the test.
  - `ShellQuote.quote("a'b c") == "'a'\\''b c'"`.
  - `JSONValue` decodes nested objects and numbers.
- [ ] **Step 5:** Run `swift test --filter MCProtocolTests`. Expected: FAIL (types missing).
- [ ] **Step 6:** Implement the types listed above in the named files.
- [ ] **Step 7:** Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 8:** Commit: `feat: scaffold package, check gate and protocol types`.

### Task 2: Rules engine (MCCore) — parallel track

**Files:**
- Create: `Sources/MCCore/{ShellSplitter,CommandRules,RuleEngine,Policy}.swift`
- Test: `Tests/MCCoreTests/{ShellSplitterTests,RuleEngineTests,EvasionTests}.swift`

**Interfaces:**
- Consumes: `JSONValue`.
- Produces:
  - `public enum RuleOutcome: Equatable, Sendable { case allow(rule: String), escalate(reason: String), undecided }`
  - `public struct Policy: Sendable { allowCommands: [CommandPattern]; escalateCommands: [CommandPattern]; static let `default`: Policy }`
  - `public struct CommandPattern: Sendable { name: String; argv: [String] /* prefix match after normalisation; "*" = any one token */ }`
  - `public struct RuleEngine: Sendable { init(policy: Policy = .default); func evaluate(toolName: String, toolInput: JSONValue, projectRoot: URL) -> RuleOutcome }`
  - `public enum ShellSplitter { static func segments(_ command: String) -> [[String]]? }`: tokenises with POSIX quoting. It splits on `;`, `&&`, `||`, `|`, `&` and newlines. It returns `nil` for anything it can't model: `$(`, backticks, `<(`, `>(`, here-docs, `eval`, unbalanced quotes.

**Evaluation rules (decided):**
1. `Read`, `Glob`, `Grep`, `LS`, `TodoWrite` → `.allow(rule: "read-only-tool")`.
2. `Edit`, `Write`, `MultiEdit`, `NotebookEdit`: resolve `tool_input.file_path` (or `notebook_path`) with symlinks and standardisation. If it's inside `projectRoot` (also resolved) → `.allow(rule: "edit-in-project")`. Otherwise → `.escalate("edit outside project")`.
3. `Bash`:
   - If `segments == nil` → `.escalate("unparseable shell")`.
   - **Normalise each segment:** drop leading `VAR=value` assignments and the wrappers `env`, `command`, `time` and `nice`; basename the executable; recurse into the third token of `bash|sh|zsh -c`; drop git global options (`-C <x>`, `-c <x>`, `--no-pager`).
   - If `sudo`, `su` or `doas` appears → escalate.
   - If any segment matches `escalateCommands` → `.escalate(<pattern name>)`.
   - If all segments match `allowCommands` → `.allow(rule: <first pattern name>)`.
   - Otherwise → `.undecided`.
4. Any other tool (WebFetch, MCP tools, …) → `.undecided`.
5. Escalate always wins over allow.

**Default escalate list:**
- git: `git push`, `git reset --hard`, `git clean`, `git branch -D`, `git rebase`, `git merge`
- GitHub CLI: `gh pr create`, `gh pr merge`, `gh release`, `gh repo delete`
- deletion: `rm -r*` (any rm with r/R in flags), `rm -f`
- privilege: `sudo` and the other privilege tools above
- remote access and transfer: `ssh`, `scp`, `rsync`, `curl` with `-X POST|PUT|DELETE|PATCH` or `-d`/`--data*`/`-F`
- deploys: `npm|pnpm|yarn publish`, `vercel`, `fly`, `kubectl`, `terraform apply|destroy`
- migrations: `php artisan migrate*`, `prisma migrate deploy`, `rails db:*`, `dropdb`, `psql` with `-c` containing `drop|delete|truncate` (case-insensitive)
- `mail`, `sendmail`

**Default allow list:**
- read and search: `ls`, `cat`, `head`, `tail`, `wc`, `grep`, `rg`, `find` (no `-delete` or `-exec`), `pwd`, `echo`, `which`
- git, read-only: `git status|diff|log|show|branch` (no args, or `--list`), `git rev-parse`
- builds and tests: `swift build|test`, `npm|pnpm|yarn test`, `npm|pnpm|yarn run test|build|lint|typecheck`, `npx vitest|jest|tsc`, `pytest`, `go test|build|vet`, `cargo test|build|check`, `php artisan test`, `composer test`, `make test`

Steps:
- [ ] **Step 1:** Write the failing `ShellSplitterTests`: quoting, each operator, newline, and `nil` for each unparseable construct.
- [ ] **Step 2:** Write the failing `RuleEngineTests`: one test per evaluation rule above, including a symlink in the project pointing outside → escalate, and `../` traversal → escalate.
- [ ] **Step 3:** Write the failing `EvasionTests`. A parameterised `@Test(arguments:)` over every Review Focus #2 input, plus `nice -n 5 git push`, `env -i git push`, `zsh -c 'rm -rf /'` and `git --no-pager push`. Each must equal `.escalate`.
- [ ] **Step 4:** Run `swift test --filter MCCoreTests`. Expected: FAIL.
- [ ] **Step 5:** Implement.
- [ ] **Step 6:** Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 7:** Commit: `feat: deterministic rules engine with evasion tests`.

### Task 3: Store (SQLite) — parallel track

**Files:**
- Create: `Sources/MCHost/Store/{SQLiteDatabase,Store,Migrations}.swift`
- Test: `Tests/MCHostTests/StoreTests.swift`

**Interfaces:**
- Consumes: protocol models.
- Produces `public final class Store: @unchecked Sendable` (serial queue inside):
  - `init(path: String) throws`, with file mode 0600; `":memory:"` is allowed for tests.
  - `func append(_ event: HostEvent) throws -> Int64`, returning the seq.
  - `func events(after seq: Int64) throws -> [(Int64, HostEvent)]`
  - `func oldestSeq() throws -> Int64?`
  - `func upsert(_ s: SessionInfo) throws`, `func sessions() throws -> [SessionInfo]`, `func removeSession(id:) throws`
  - `func insert(_ d: DecisionRecord) throws`
  - `func decision(requestId: String) throws -> DecisionRecord?`
  - `func resolve(id: UUID, verdict: Verdict, by: DecidedBy, reason: String?, at: Date) throws -> DecisionRecord?`: only acts while `pending`; returns the existing record unchanged if already resolved.
  - `func expire(id: UUID, at: Date) throws`
  - `func pendingDecisions() throws -> [DecisionRecord]`
  - `func pruneEvents(keepLast n: Int) throws`, keeping a snapshot boundary.

Steps:
- [ ] **Step 1:** Write failing tests:
  - seq increases monotonically;
  - `events(after:)` replays exactly;
  - resolve is idempotent (Review Focus #3/#5);
  - a resolved decision can't be re-resolved to the other verdict;
  - pending decisions survive reopening the same file;
  - the file mode is 0600;
  - triggers reject `UPDATE`/`DELETE` on `events` except via `pruneEvents`, which keeps the audit `decisions` table intact;
  - every SQLite error path is surfaced as `StoreError` (use a corrupt file to hit it).
- [ ] **Step 2:** Run. Expected: FAIL.
- [ ] **Step 3:** Implement with prepared statements only (`sqlite3_bind_*`), no string-built SQL with values. WAL mode.
- [ ] **Step 4:** Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 5:** Commit: `feat: SQLite store with append-only events`.

### Task 4: Tmux controller and worker settings — parallel track

**Files:**
- Create: `Sources/MCHost/Process/{ProcessRunning,SystemProcessRunner}.swift`, `Sources/MCHost/Sessions/{TmuxController,WorkerSettings,SessionNaming,ProjectScanner}.swift`
- Test: `Tests/MCHostTests/{TmuxControllerTests,WorkerSettingsTests,SessionNamingTests,ProjectScannerTests,TmuxIntegrationTests}.swift`

**Interfaces:**
- Produces:
  - `public protocol ProcessRunning: Sendable { func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult }`
  - `public struct ProcessResult: Sendable { status: Int32; stdout: Data; stderr: Data }`
  - `public struct SystemProcessRunner: ProcessRunning`
  - `public struct TmuxController: Sendable`:
    - `init(runner: ProcessRunning, tmux: URL, server: String = "mission-control")`
    - `func start(name: String, cwd: URL, env: [String: String], command: [String]) async throws`, which runs `new-session -d -s name -c cwd -e K=V… -- command…`
    - `func sendText(name: String, text: String) async throws`, which runs `send-keys -t name -l -- text` followed by `send-keys -t name Enter`
    - `func interrupt(name:) async throws` (Escape), `func kill(name:) async throws`, `func list() async throws -> [String]`
    - `func capture(name: String, lines: Int) async throws -> String`
  - `public enum WorkerSettings { static func make(hookBinary: URL, timeoutSeconds: Int = 86400) throws -> Data }`: JSON registering `PermissionRequest`, `Notification`, `Stop` and `StopFailure`, each command `"<hookBinary>" <kind-raw-value>`. Use Task 0's verified schema.
  - `public enum SessionNaming { static func name(project: String, id: String) -> String }`: `[a-z0-9-]` only, max 40 chars, plus `-` and the first 6 characters of the id.
  - `public struct ProjectScanner { init(roots: [URL]); func scan() throws -> [ProjectInfo] }`: direct children containing `.git`, sorted by name, symlinks not followed.

Steps:
- [ ] **Step 1:** Write failing unit tests with a `FakeProcessRunner` that records argv. Assert exact argv arrays for every controller call, including text containing `;`, `$(…)` and a leading `-`. Those must be passed literally after `--`/`-l`.
- [ ] **Step 2:** Write the failing `TmuxIntegrationTests` against real tmux. Use a unique server name per test and run `cat` as the command. Start, `sendText("hello")`, capture contains `hello`, kill, and `list` is empty.
- [ ] **Step 3:** Write the failing `WorkerSettingsTests`, a golden JSON comparison; a hook path with spaces must be quoted correctly in the command string. Also write the `SessionNaming` and `ProjectScanner` tests, using a temp dir tree with a symlink.
- [ ] **Step 4:** Run. Expected: FAIL. Implement. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 5:** Commit: `feat: tmux controller, worker settings, project scanner`.

### Task 5: Unix socket server and `mc-hook` — parallel track

**Files:**
- Create: `Sources/MCSocket/{UnixSocketServer,UnixSocketClient,PeerCredentials}.swift`, `Sources/MCHookKit/{HookRunner,HookOutput,HookTransport}.swift`, `Sources/mc-hook/main.swift`
- Test: `Tests/MCSocketTests/UnixSocketTests.swift`, `Tests/MCHookKitTests/HookRunnerTests.swift`

**Interfaces:**
- Produces:
  - `public final class UnixSocketServer: Sendable`: `init(path: String, handler: @escaping @Sendable (LineConnection) async -> Void) throws`, `func start() throws`, `func stop()`. It creates the parent dir 0700 and the socket 0600, removes a stale socket file only if it is a socket owned by us, and rejects peers whose uid ≠ `getuid()`.
  - `public actor LineConnection { func readLine() async throws -> Data?; func write(_ data: Data) async throws; func close() }`, which enforces `LineCodec.maxLineBytes`.
  - `public enum UnixSocketClient { static func connect(path: String) async throws -> LineConnection }`
  - `public protocol HookTransport: Sendable { func send(_ envelope: HookEnvelope) async throws -> HookReply }`
  - `public struct HookRunner`:
    - `static func run(kind: String, stdin: Data, env: [String: String], transport: HookTransport, retryDelay: Duration = .seconds(2), maxAttempts: Int = .max) async -> HookOutput`
  - `public struct HookOutput: Equatable { stdout: Data; exitCode: Int32 }`
- `mc-hook` main: read stdin, capped at 1 MiB. `transport` = Unix socket at `MC_HOOK_SOCKET`. Write `HookOutput`, then exit.

**HookRunner behaviour (decided):**
- An unknown kind, a missing `MC_SESSION_ID`/`MC_HOOK_SOCKET`, invalid JSON or an oversize stdin → empty stdout, exit 0.
- `notification`, `stop` and `stopFailure` → send once, ignore the reply and any error, then empty stdout and exit 0.
- `permissionRequest` → generate one `requestId` (UUID) per hook invocation and put it in `HookEnvelope.requestId`. Send. On a connection error, retry with `retryDelay` up to `maxAttempts`, re-sending the same `requestId` so the host dedupes. Claude's stdin carries no tool-use id (verified in `docs/notes/hook-behaviour.md`).
  - A reply with a verdict → stdout is the Task 0 verified allow/deny JSON, with the message passed through `TextSanitizer.plain(…, 500)`.
  - A reply with a nil verdict, or attempts exhausted → empty stdout, exit 0 (normal prompt).

Steps:
- [ ] **Step 1:** Write the failing `UnixSocketTests`:
  - echo round-trip;
  - socket file mode 0600 and dir mode 0700;
  - an over-cap line closes the connection;
  - a stale socket is replaced;
  - a non-socket file at the path makes `start` throw instead of deleting it;
  - many concurrent connections (100) all complete.
- [ ] **Step 2:** Write the failing `HookRunnerTests` with a scripted fake transport:
  - every branch above;
  - Review Focus #1: the transport fails 3 times, then replies allow → allow JSON after 3 retries (`retryDelay: .zero`);
  - the transport always fails with `maxAttempts: 3` → empty output, exit 0;
  - the deny message is sanitised.
- [ ] **Step 3:** Run. Expected: FAIL. Implement (POSIX `socket`/`bind`/`listen` + `DispatchSource`, or `NWListener` with a `.unix` endpoint; builder's call). Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 4:** Commit: `feat: unix socket server and mc-hook relay`.

### Task 6: ntfy notifier — parallel track

**Files:**
- Create: `Sources/MCHost/Notify/{HTTPPosting,NtfyNotifier,NtfyConfig}.swift`
- Test: `Tests/MCHostTests/NtfyNotifierTests.swift`

**Interfaces:**
- `public protocol HTTPPosting: Sendable { func post(_ url: URL, body: Data, headers: [String: String]) async throws -> Int }`
- `public struct URLSessionPoster: HTTPPosting`
- `public struct NtfyConfig: Codable, Sendable { server: URL /* default https://ntfy.sh */; topic: String; enabled: Bool; static func generate() -> NtfyConfig }`: the topic is `mc-` plus 32 random base32 chars from `SecRandomCopyBytes`.
- `public struct NtfyNotifier: Sendable { init(config: NtfyConfig, http: HTTPPosting, log: @Sendable (String) -> Void); func notify(headline: String) async }`: the body is `TextSanitizer.plain(headline, 120)`, with header `Title: Mission Control`. Non-2xx responses or throws are logged via `log` and never propagate. Disabled config → no request.

Steps:
- [ ] **Step 1:** Write failing tests:
  - the URL is `server/topic`;
  - the body is sanitised and truncated (Review Focus #4: a 5 MB string with ANSI → ≤ 120 chars, no ESC);
  - a disabled config sends nothing;
  - 500 and throwing responses are each logged once;
  - generated topics are unique across 1,000 calls and match `^mc-[a-z2-7]{32}$`.
- [ ] **Step 2:** Run. Expected: FAIL. Implement. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 3:** Commit: `feat: headline-only ntfy notifier`.

### Task 7: Client connection — parallel track

**Files:**
- Create: `Sources/MCClient/{HostAddress,SSHCommand,ByteChannel,HostConnection,Backoff}.swift`
- Test: `Tests/MCClientTests/*.swift`

**Interfaces:**
- Consumes: `ClientMessage`, `ServerMessage`, `LineCodec`, `ShellQuote`.
- Produces:
  - `public struct HostAddress: Codable, Sendable, Hashable { let value: String; init?(_ raw: String) }`: accepts only `^[A-Za-z0-9][A-Za-z0-9._-]*(@[A-Za-z0-9][A-Za-z0-9._-]*)?$`, so there's no leading `-` (prevents ssh option injection).
  - `public enum SSHCommand { static func arguments(host: HostAddress, socketPath: String) -> [String] }` returns `["-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2", "--", host.value, "nc -U " + ShellQuote.quote(socketPath)]`.
  - `public protocol ByteChannel: Sendable { func lines() -> AsyncThrowingStream<Data, Error>; func write(_ data: Data) async throws; func close() async }`
  - Implementations: `SSHChannel` (spawns `/usr/bin/ssh`) and `LocalSocketChannel` (direct Unix socket, for host+client on one Mac).
  - `public enum ConnectionState: Equatable, Sendable { case connecting, connected, reconnecting(attempt: Int), failed(String) }`
  - `public actor HostConnection`:
    - `init(makeChannel: @escaping @Sendable () async throws -> ByteChannel, backoff: Backoff = .default, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) })`
    - `func start()`, `func send(_ m: ClientMessage) async throws`
    - `nonisolated var messages: AsyncStream<ServerMessage>`, `nonisolated var states: AsyncStream<ConnectionState>`
    - `var lastSeq: Int64?`
  - On (re)connect it sends `.hello(cursor: lastSeq)`, updates `lastSeq` from each `.event`, and drops events with seq ≤ `lastSeq` (dedupe).
  - `public struct Backoff: Sendable { static let `default` = Backoff(delays: [1, 2, 4, 8, 15, 30]) /* seconds, last repeats */ }`

Steps:
- [ ] **Step 1:** Write failing tests with a fake channel:
  - `HostAddress` rejects `-oProxyCommand=x`, `a b`, `a;b` and the empty string;
  - exact `SSHCommand` argv, including a socket path with spaces and `'`;
  - the hello cursor on first connect is nil;
  - after a drop, it reconnects with the last seq (Review Focus #3);
  - duplicate seqs are dropped;
  - backoff sequence and state transitions;
  - send while disconnected throws `ConnectionError.notConnected`.
- [ ] **Step 2:** Write the failing `LocalSocketChannel` integration test against a real `MCSocket.UnixSocketServer`. **This step waits for Task 5 to merge**; Steps 1 and 3 for the SSH/fake parts can proceed in parallel before it.
- [ ] **Step 3:** Run. Expected: FAIL. Implement. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 4:** Commit: `feat: client host connection with replay and backoff`.

### Task 8: Design system and views (MCUI) — parallel track

Load the skills `liquid-glass-design` and `swiftui-patterns`. The look must meet spec §6a.

**Files:**
- Create: `Sources/MCUI/Theme/{Palette,Typography,Metrics,Motion}.swift`
- Create: `Sources/MCUI/Model/{AppModel,InboxSelection}.swift`
- Create: `Sources/MCUI/Views/{RootView,Sidebar,InboxView,DecisionCard,SessionsBoard,SessionRow,StatusChip,SessionDetail,TerminalPane,NewSessionSheet,ConnectionView,MenuBarView,EmptyStates}.swift`
- Test: `Tests/MCUITests/{AppModelTests,KeyboardTests}.swift`, `Tests/MCUITests/Snapshots/*`

**Interfaces:**
- Consumes: protocol models.
- Produces:
  - `@MainActor @Observable public final class AppModel`:
    - Properties: `sessions: [SessionInfo]`, `pending: [DecisionRecord]` (sorted by `createdAt`, oldest first), `connection: ConnectionState`, `selection: InboxSelection`, `projects: [ProjectInfo]`.
    - `func apply(_ event: HostEvent)` and `func apply(_ message: ServerMessage)`.
    - `var onSend: (ClientMessage) -> Void`
    - Intents: `approveSelected()`, `denySelected(message: String?)`, `moveSelection(by: Int)`, `startSession(projectPath:prompt:)`, `sendText(sessionId:text:)`, `interrupt(sessionId:)`.
    - Optimistic: approve/deny removes the card immediately. A later `decisionResolved` from a different verdict replaces it with the authoritative state and shows a toast (Review Focus #5).
  - `TerminalPane`: `NSViewRepresentable` wrapping SwiftTerm `LocalProcessTerminalView`, started with `/usr/bin/ssh` plus args `["-t", "--", host, "tmux -L mission-control attach -t " + ShellQuote.quote(name)]`. On the Studio itself it uses `tmux` directly.
  - `RootView(model: AppModel, terminalHost: HostAddress?)`

**Visual direction (decided; details are the builder's):**
- A dark-first graphite window with a Liquid Glass sidebar and toolbar.
- The inbox is the hero. Cards show:
  - the headline (SF Pro semibold);
  - the project · session · age in a quiet secondary line;
  - the command or path in SF Mono inside a recessed well, as plain `Text` from `TextSanitizer`;
  - approve and deny as large hit targets with key hints.
- A single signal colour (e.g. electric amber) is used only for waiting-on-you: the sidebar badge, the card accent and the session chip.
- Springs ~0.25 s for card insert/remove. The empty inbox is a calm "All clear" state.
- Keyboard: `j`/`k`, `a`, `d`, `r`, `⌘N`, `⌘1`–`⌘3`, via `onKeyPress` and commands.

Steps:
- [ ] **Step 0 (can start before Xcode):** Write 2–3 static SwiftUI mockup variants of the inbox (built with `swift build`, screenshotted via the app) and show them to the user to choose a direction. Record the choice in `docs/notes/ui-direction.md`.
- [ ] **Step 1:** Write the failing `AppModelTests`:
  - snapshot then incremental events reach the expected state;
  - selection wraps and clamps;
  - approve emits `.decide(id, .allow, nil)` and removes the card optimistically;
  - a conflicting `decisionResolved` restores the card state and sets a toast;
  - `sessionRemoved` clears the selection when it pointed at that session;
  - ServerMessage `.projects` updates the projects.
- [ ] **Step 2:** Write the failing `KeyboardTests`, mapping key events to intents (the mapping lives in a pure `KeyMap.intent(for:)`).
- [ ] **Step 3:** Write failing snapshot tests (`assertSnapshot(of: NSHostingController(rootView:), as: .image(size:))`). Cover every view in dark and light, with empty, typical (5 sessions, 3 decisions) and hostile data (a 5 KB command with ANSI and RTL characters, rendered truncated and inert: Review Focus #4). `TerminalPane` is constructed in a test and its argv asserted, not snapshotted.
- [ ] **Step 4:** Run. Expected: FAIL. Implement and record snapshots. Review them visually against §6a, and iterate until they look sick. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 5:** Commit: `feat: Mission Control design system and views`.

### Task 9: Host engine and control server — after Tasks 2–6

**Files:**
- Create: `Sources/MCHost/Engine/{HostEngine,DecisionWaiters,Headline,ControlServer,HookIntake,HostPaths,HostConfig}.swift`
- Test: `Tests/MCHostTests/{HostEngineTests,ControlServerTests,HostIntegrationTests}.swift`

**Interfaces:**
- Consumes: `RuleEngine`, `Store`, `TmuxController`, `WorkerSettings`, `SessionNaming`, `ProjectScanner`, `UnixSocketServer`, `NtfyNotifier`, `ProcessRunning`.
- Produces:
  - `public struct HostPaths { root: URL /* ~/Library/Application Support/MissionControl */; controlSocket, hookSocket, database, settingsDir, config: URL; static func standard() -> HostPaths }`
  - `public struct HostConfig: Codable { projectRoots: [String] /* default ["~/code"] */; ntfy: NtfyConfig; claudePath: String /* resolved at first run */ }`, file mode 0600.
  - `public actor HostEngine`:
    - `init(store: Store, rules: RuleEngine, tmux: TmuxController, notifier: NtfyNotifier?, paths: HostPaths, config: HostConfig, hookBinary: URL, clock: @Sendable () -> Date)`
    - `func handleHook(_ env: HookEnvelope) async -> HookReply`
    - `func handle(_ msg: ClientMessage) async -> [ServerMessage]`
    - `func subscribe(from cursor: Int64?) async -> AsyncStream<ServerMessage>`
    - `func start() async throws`: reconcile sessions with `tmux.list()`, marking missing ones `done`.
  - `public enum Headline { static func make(toolName: String, input: JSONValue, project: String) -> String }`, e.g. "atelier · Bash: git push origin main", sanitised to 120 chars.
  - `public final class ControlServer`, which binds `UnixSocketServer` (control socket) to `HostEngine`.

**Engine behaviour (decided):**
- `permissionRequest`:
  - Rules `.allow` → record the decision (decidedBy `.rule`, status allowed) and reply allow at once.
  - `.escalate` or `.undecided` → look up `requestId`.
    - If it exists and is pending → re-attach a waiter (Review Focus #1).
    - If it exists and is resolved → reply with its verdict.
    - Otherwise → insert pending, emit `decisionCreated`, set the session to `waitingOnMe`, ntfy the headline, and suspend until resolved.
  - The waiter is a continuation keyed by decision id. When a hook connection closes with the decision still pending, start a **10 s grace period**:
    - If the same `requestId` re-attaches (host or socket blip), keep it pending.
    - Otherwise mark it `expired` with reason "answered in terminal or session ended" and emit `decisionResolved`. Claude kills the hook when the user answers the native dialog (verified).
    - Test this with an injectable grace duration.
- `decide` → `store.resolve`. If a record is returned → emit `decisionResolved` and resume the waiter. Session status returns to `working` when it has no other pending decisions.
- `notification` → the session goes to `waitingOnMe` if the payload's notification type is `idle_prompt`, `agent_needs_input` or `elicitation_dialog`, plus an ntfy headline "<project> needs you". `stop` → `idle`. `stopFailure` → `errored`.
- `startSession`:
  - Validate that `projectPath` is one of the `ProjectScanner` results (no arbitrary paths) and that the prompt is ≤ 10 KB.
  - Write the settings file (0600) and `tmux.start` with env `MC_SESSION_ID`, `MC_HOOK_SOCKET` and the command `[claudePath, "--settings", file, "--permission-mode", "default"] + (prompt.map { [$0] } ?? [])`. `--permission-mode default` is required: the user's global default is auto mode, which suppresses permission prompts (verified).
  - Upsert the session and emit `sessionUpdated`.
- `sendText`/`interrupt`/`retire`: only for known session ids (else `.error("unknown session")`). Text ≤ 10 KB.
- `listProjects` → `.projects`.
- `subscribe(from:)`:
  - If the cursor is nil or older than `store.oldestSeq` → a `.snapshot` event first (synthetic seq = the current max).
  - Otherwise replay `events(after:)`.
  - Then live events.

Steps:
- [ ] **Step 1:** Write failing `HostEngineTests` with fakes (fake runner, `":memory:"` store, a fake HTTP poster, a fixed clock). Cover:
  - each bullet above;
  - Review Focus #1: a hook disconnects, re-sends the same `requestId` and gets the later decision;
  - Review Focus #3: replay from the cursor, and a snapshot when the cursor is too old;
  - Review Focus #5: two `decide` calls with opposite verdicts → the first wins, both clients get the same `decisionResolved`, and the second call yields no second event;
  - `startSession` with a path outside the scanned projects → error;
  - an ntfy headline never contains `tool_input` beyond `Headline.make`.
- [ ] **Step 2:** Write the failing `HostIntegrationTests`: a real `UnixSocketServer`, a real tmux running a fake "agent" script that invokes the real built `mc-hook` binary with a permission payload. Approve via a control connection and assert the script receives the allow JSON. Also cover deny and the rule auto-allow path.
- [ ] **Step 3:** Run. Expected: FAIL. Implement. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 4:** Commit: `feat: host engine and control server`.

### Task 10: App wiring (both roles) — after Tasks 7–9

**Files:**
- Create: `Sources/MissionControl/MissionControlApp.swift` (≤ 30 lines), `Sources/MCUI/App/{RoleStore,AppCoordinator,HostRuntime,NotificationRouter,LoginItem}.swift`
- Test: `Tests/MCUITests/{RoleStoreTests,AppCoordinatorTests,NotificationRouterTests}.swift`

**Interfaces:**
- `public enum AppRole: String, Codable { host, client, both }`, persisted in `UserDefaults` by `RoleStore`. First launch shows a role picker in `ConnectionView`.
- `@MainActor public final class AppCoordinator`: `init(role: AppRole, model: AppModel, makeConnection: (AppRole) -> HostConnection, host: HostRuntime?, notifications: NotificationRouter)`, `func start() async`. It pipes `HostConnection.messages` into `model.apply`, and `model.onSend` into `connection.send`.
- `public final class HostRuntime`: builds a `HostEngine` and `ControlServer` from `HostPaths.standard()`. It locates `mc-hook` at `Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("mc-hook")`, and registers `SMAppService.mainApp` as the login item when the role is host/both.
- `public final class NotificationRouter`:
  - On `decisionCreated` it posts a `UNNotification`. The body is the headline; the category `DECISION` has actions `APPROVE` and `DENY`.
  - Action responses map to `.decide`.
  - It only posts while the app is not frontmost, or the inbox is not visible.
- `MissionControlApp`: a `WindowGroup` with `RootView` and a `MenuBarExtra` with `MenuBarView` (pending count in the signal colour).

Steps:
- [ ] **Step 1:** Write the failing tests:
  - `RoleStore` persistence;
  - the coordinator wires messages both ways (fake connection);
  - the router maps an action to `.decide` and suppresses posting while the inbox is visible, via an injected `UNUserNotificationCenter` wrapper protocol.
- [ ] **Step 2:** Run. Expected: FAIL. Implement. Run `scripts/check.sh`. Expected: PASS, 100%.
- [ ] **Step 3:** Commit: `feat: app wiring for host and client roles`.

### Task 11: Packaging, install, end-to-end — after Task 10

**Files:**
- Create: `scripts/build-app.sh`, `scripts/install.sh`, `scripts/e2e.sh`, `Resources/Info.plist`, `README.md`

Steps:
- [ ] **Step 1: `build-app.sh`.**
  - Runs `scripts/check.sh` first and aborts on failure.
  - Then `swift build -c release`.
  - Assembles `build/Mission Control.app`: `Contents/MacOS/MissionControl` and `mc-hook`, plus `Info.plist`. The bundle id is `app.missioncontrol.MissionControl`, `LSMinimumSystemVersion` is 26.0, with `NSUserNotificationsUsageDescription`.
  - Signs with `codesign --force --sign - --options runtime` on each binary, then the bundle.
- [ ] **Step 2: `install.sh [--local] [--to <laptop-host>]`.**
  - `--local`: copies to `/Applications`.
  - `--to`: validates the host with the same regex as `HostAddress`, then `rsync -a --delete -e ssh "build/Mission Control.app" <host>:/Applications/`.
  - Prints the next steps.
- [ ] **Step 3: `e2e.sh`.**
  - Launches the built host runtime headless (`MissionControl --host-only` flag, handled in `AppCoordinator`) with a temp `HostPaths` root.
  - Starts a session whose "claude" is a fake agent script, triggers a permission request, approves it through `nc -U` with a `ClientMessage`, and asserts the agent got the allow.
  - Then runs once against real `claude` with a harmless prompt ("run `git push --dry-run` in this repo") and asserts a pending decision appears. The real-claude part is skipped when `MC_E2E_REAL=0`.
- [ ] **Step 4: `README.md`.** Covers install on the Studio (role host), install on the laptop (role client, host address), enabling Remote Login, Tailscale advice, ntfy topic subscription on the phone, and the security model summary from spec §11a.
- [ ] **Step 5:** Run `scripts/e2e.sh`. Expected: PASS. Install with `--local` on the Studio and `--to <laptop>`. Smoke test by hand: start a session from the laptop, approve a push prompt, and receive the phone push.
- [ ] **Step 6:** Commit: `chore: packaging, install and e2e scripts`.

---

## After the POC

The next plan covers Step 2, the supervisor (spec §10). Run a Fable architecture review on it before building, as spec §11a requires.
