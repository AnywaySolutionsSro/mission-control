import Foundation
import MCProtocol
import Testing
@testable import MCCore

private let anyRoot = URL(fileURLWithPath: "/tmp")

/// A project root holding a `.git` directory, shared read-only by the Bash tests.
let gitProject: URL = {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mccore-git-project")
    try? FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
    return url
}()

/// Evaluates `command` from the root of a project that has a `.git` directory.
func bash(_ command: String, policy: Policy = .default) -> RuleOutcome {
    RuleEngine(policy: policy, home: "/Users/tester").evaluate(
        toolName: "Bash", toolInput: .object(["command": .string(command)]), projectRoot: gitProject, cwd: gitProject
    )
}

/// Single-quotes `s` for a POSIX shell.
func quoted(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

@Suite struct RuleEngineToolTests {
    @Test func todoWriteIsAllowed() {
        #expect(RuleEngine(home: "/Users/tester").evaluate(toolName: "TodoWrite", toolInput: .null, projectRoot: anyRoot) == .allow(rule: "read-only-tool"))
    }

    /// F6: reads are scoped (see ReadScopeTests); one that names nothing placeable asks.
    @Test(arguments: ["Read", "Glob", "Grep", "LS"])
    func readToolsWithoutAPlaceAreUndecided(_ tool: String) {
        #expect(RuleEngine(home: "/Users/tester").evaluate(toolName: tool, toolInput: .null, projectRoot: anyRoot) == .undecided)
    }

    @Test(arguments: ["WebFetch", "WebSearch", "Task", "mcp__github__create_issue", "bash", "read"])
    func otherToolsAreUndecided(_ tool: String) {
        let input = JSONValue.object(["command": .string("ls"), "file_path": .string("/tmp/x")])
        #expect(RuleEngine(home: "/Users/tester").evaluate(toolName: tool, toolInput: input, projectRoot: anyRoot) == .undecided)
    }
}

@Suite struct RuleEngineBashTests {
    @Test(arguments: [
        ("ls -la", "ls"), ("cat README.md | head -n 5", "cat"), ("tail -n 20 log; wc -l a b", "tail"),
        ("grep -rn needle .", "grep"), ("rg -n foo src", "rg"), ("find . -name '*.swift' -type f", "find"),
        ("pwd && echo done", "pwd"), ("which swift", "which"), ("LS", "ls"), ("echo rm -rf /", "echo"),
        ("git status", "git status"), ("git diff --stat --no-ext-diff", "git diff"),
        ("git log --oneline -n 5", "git log"), ("git log -n=3 --name-only main", "git log"),
        ("git show --no-ext-diff HEAD", "git show"), ("git diff --cached --no-ext-diff --no-textconv --name-status", "git diff"),
        ("git branch", "git branch"), ("git branch --list 'feat*'", "git branch --list"),
        ("git rev-parse HEAD", "git rev-parse"),
        ("swift build", "swift build"), ("swift test --parallel", "swift test"), ("swift build -c release", "swift build"),
        ("swift test --filter Foo --skip=Bar -v --enable-code-coverage", "swift test"),
        ("npm test", "npm test"), ("pnpm test", "pnpm test"), ("yarn test", "yarn test"),
        ("npm run lint && npm run typecheck", "npm run lint"), ("pnpm run build", "pnpm run build"),
        ("yarn run test", "yarn run test"), ("npx vitest run", "npx vitest run"), ("npx vitest", "npx vitest"),
        ("npx vitest run src/a.test.ts", "npx vitest run"), ("npx vitest src/a.test.ts", "npx vitest"),
        ("npx jest", "npx jest"), ("npx jest src/a.test.ts", "npx jest"),
        ("npx tsc --noEmit", "npx tsc"), ("npx tsc -p tsconfig.app.json", "npx tsc"), ("npx tsc", "npx tsc"),
        ("pytest -q", "pytest"), ("pytest -x -v -k slow tests/unit", "pytest"), ("pytest -k=fast", "pytest"),
        ("go test ./...", "go test"), ("go test -run TestX -v -count=1 -race -short -timeout 30s -cover ./pkg/...", "go test"),
        ("cargo test --release -p core --lib -- my_test other", "cargo test"), ("cargo check --all-targets -q", "cargo check"),
        ("go build", "go build"), ("go vet ./...", "go vet"), ("cargo test", "cargo test"),
        ("cargo build", "cargo build"), ("cargo check", "cargo check"), ("php artisan test", "php artisan test"),
        ("composer test", "composer test"), ("make test", "make test"),
        ("time swift build", "swift build"), ("time -p swift build", "swift build"),
        ("nice -n 5 swift build", "swift build"), ("nice --adjustment=5 make test", "make test"),
        ("command -p ls", "ls"), ("env ls", "ls"), ("exec ls", "ls"), ("nohup make test", "make test"),
        ("builtin echo hi", "echo"), ("noglob ls", "ls"), ("nocorrect ls", "ls"), ("- ls", "ls"),
        ("bash -c 'ls -la'", "ls"), ("sh -c 'git status && git diff --no-ext-diff'", "git status"), ("zsh -c ''; ls", "ls"),
        ("echo '[' 'a*'", "echo"), ("env -- ls", "ls"), ("env - ls", "ls"),
        // Round 2, B3: rg takes options from a closed safe set.
        ("rg -i -g '*.swift' foo", "rg"), ("rg -in foo", "rg"), ("rg -A 3 -B 2 foo src", "rg"),
        ("rg --hidden --files", "rg"), ("rg '--glob=*.ts' --type swift foo", "rg"), ("rg -- -foo .", "rg"),
        // U1: fd duplication is not a file redirection.
        ("swift test 2>&1 | tail -20", "swift test"), ("swift build >&2", "swift build"),
        ("make test 1>&2", "make test"), ("ls 2>&-", "ls"), ("swift test 2>&1 | grep -n error", "swift test"),
        ("swift test 2>&1 | head -50", "swift test"),
        // U2: clusters of no-value safe flags.
        ("pytest -qx", "pytest"), ("cargo test -qv", "cargo test"),
        // U3
        ("git log -5", "git log"), ("git log --oneline -20 -- Sources/x.swift docs", "git log"),
        ("cargo test my_test", "cargo test"), ("cargo test -- --nocapture", "cargo test"),
        ("cargo test parser -- --nocapture --test-threads=1 --exact --ignored name", "cargo test"),
        ("npx vitest run auth", "npx vitest run"),
    ] as [(String, String)])
    func allowsListedCommands(_ command: String, _ rule: String) {
        #expect(bash(command) == .allow(rule: rule))
    }

    @Test(arguments: [
        "", "   ", "# only a comment", "FOO=1", "cd sub && swift test", "npm install", "rm file.txt",
        "./ls", "/bin/ls", "ls > out.txt", "ls 2>/dev/null", "bash -c 'ls' > out", "echo $HOME", "ls *.swift",
        "FOO=1 ls", "env FOO=1 ls", "env -i ls", "env -u X ls", "env --ignore-environment ls", "env --unset X ls",
        "env --unset=X ls", "env --bogus ls",
        "git -c core.pager=less log", "git --git-dir=x status", "git --work-tree . status", "git -p log",
        "git --no-pa log", "git --version", "git", "git STATUS", "git branch new-branch", "git branch --list --all",
        "git branch -m old new", "git diff --output=/tmp/x", "git log --out /tmp/x", "git show --output x",
        "find . -delete", "find . -exec cat {} ';'", "find . -execdir ls ';'", "find . -fprint x",
        "rg --pre cat x", "rg --pre=cat x", "command -v ls", "nice -5 ls", "time -o out ls", "time -x ls",
        "exec -a name ls", "nohup -x ls", "bash script.sh", "bash -x script.sh", "python3 -c 'print(1)'",
        "xargs rm", "curl https://example.com", "curl -X GET https://example.com", "psql -c 'select 1'",
        "rails console", "terraform plan", "git stash push -m wip", "ls && cd /", "rm", "psql -c",
        // I3: git read-only commands only without global options, from a closed flag set.
        "git -C sub status", "git --no-pager log", "git -C sub --no-pager log", "git diff", "git show HEAD",
        "git diff --stat", "git log -p", "git diff --no-ext-diff --ext-diff",
        "git log -n", "git log -- /abs", "git log -- ../x", "git log -5x", "gh pr --web", "gh pr -R o/r",
        // C1: build and test tools only with flags from a closed set.
        "swift build -c fast", "swift build --scratch-path /tmp/x", "swift test --filter",
        "cargo test -- --nocapture=1", "cargo test -- --test-threads=x", "cargo test -- --test-threads=",
        "cargo test -- --bogus", "cargo test -- -q", "cargo test -x", "npx vitest run -t x", "npx tsc -p ../x", "npx tsc -p /abs", "npx tsc src/a.ts", "pytest ../x", "pytest /abs",
        "pytest ~/x", "pytest a/../../b", "go test /abs", "go test ''", "npx vitest init", "npx vitest bench",
        // Round 2: B1 value flags never take a value starting with "-".
        "cargo test -p --release", "cargo test --package=-x", "swift test --filter -x", "pytest -k -x",
        // B3 rg options outside the safe set
        "rg --hostname-bin=./h.sh --hyperlink-format=default foo f.txt", "rg --hostname-bin ./h.sh foo",
        "rg --pre-glob '*.gz' foo", "rg -z foo", "rg --hyperlink-format=default foo", "rg -A",
        // B6 pytest argument files
        "pytest @args.txt", "pytest @/abs/file",
        // U1: file redirections still count
        "ls >&file", "ls 2>&1 >out", "ls &>out", "ls 2>&1x", "ls 2>& 1x", "swift test 2>&1 > log",
        // Round 3: a digit followed by a combining mark is one Character but a file name to the shell.
        "echo payload >&1\u{301}", "echo payload >&1\u{FE0F}", "echo payload >&0\u{20E3}", "ls 2>&1\u{301}",
        "ls <&1\u{301}", "git log -5\u{301}", "cargo test -- --test-threads=1\u{301}", "cargo test -- --test-threads=\u{0663}",
        "git log -\u{0665}",
        // U2: a cluster with a value flag or unknown letter
        "pytest -qp evil", "pytest -qk x", "pytest -q-x",
        "npx vitest run --watch", "npm test -- --watch", "make test V=1", "composer test -d x", "php artisan test --x",
    ])
    func leavesOtherCommandsUndecided(_ command: String) {
        #expect(bash(command) == .undecided)
    }

    @Test(arguments: [
        ("git push origin main", "git push"), ("git reset HEAD~1 --hard", "git reset --hard"),
        ("git clean -fdx", "git clean"), ("git branch -D old", "git branch -D"),
        ("git branch --delete old", "git branch -D"), ("git branch -d old", "git branch -D"),
        ("git rebase main", "git rebase"), ("git merge feat", "git merge"), ("git PUSH", "git push"),
        ("gh pr create --fill", "gh pr create"), ("gh pr merge 3", "gh pr merge"),
        ("gh release create v1", "gh release"), ("gh repo delete me/x", "gh repo delete"),
        ("rm -rf build", "rm -r"), ("rm -R x", "rm -r"), ("rm --recursive x", "rm -r"), ("rm --rec x", "rm -r"),
        ("rm -f x", "rm -f"), ("rm x --force", "rm -f"), ("find . -exec rm -rf {} +", "rm -r"),
        ("sudo ls", "sudo"), ("su root", "su"), ("doas ls", "doas"), ("echo ok | sudo tee x", "sudo"),
        ("echo sudo", "sudo"), ("ls; /usr/bin/SUDO -s", "sudo"),
        ("ssh host", "ssh"), ("scp a host:b", "scp"), ("rsync -a a b", "rsync"),
        ("curl -X POST https://x", "curl upload"), ("curl -XPUT x", "curl upload"),
        ("curl --request=delete x", "curl upload"), ("curl --request patch x", "curl upload"),
        ("curl -d a=b x", "curl upload"), ("curl -sSd a x", "curl upload"), ("curl --data-raw x u", "curl upload"),
        ("curl -F f=@x u", "curl upload"), ("curl --form f=1 u", "curl upload"), ("curl --json {} u", "curl upload"),
        ("curl -T f u", "curl upload"), ("curl --upload-file f u", "curl upload"),
        ("npm publish", "npm publish"), ("pnpm publish", "pnpm publish"), ("yarn publish", "yarn publish"),
        ("npm --access=public publish", "npm publish"),
        ("vercel --prod", "vercel"), ("fly deploy", "fly"), ("flyctl deploy", "flyctl"), ("kubectl get pods", "kubectl"),
        ("terraform apply", "terraform apply"), ("terraform -chdir=infra destroy", "terraform destroy"),
        ("php artisan migrate", "php artisan migrate"), ("php artisan migrate:fresh", "php artisan migrate"),
        ("./artisan migrate", "artisan migrate"), ("php -d x=1 ./artisan migrate:rollback", "artisan migrate"),
        ("prisma migrate deploy", "prisma migrate deploy"), ("npx prisma migrate deploy", "prisma migrate deploy"),
        ("bin/rails db:migrate", "rails db:*"), ("bundle exec rake db:drop", "rake db:*"), ("dropdb app", "dropdb"),
        ("psql -c 'DROP TABLE x'", "psql -c destructive"), ("psql --command='truncate t'", "psql -c destructive"),
        ("psql -qc 'Delete from t'", "psql -c destructive"),
        ("psql --comm 'drop table t'", "psql -c destructive"), ("psql -cdrop", "psql -c destructive"),
        ("mail -s hi a@b", "mail"), ("sendmail a@b", "sendmail"),
        ("xargs bash -c 'ls; git push'", "git push"), ("timeout 5 git push", "git push"),
        ("ls > ssh", "ssh"), ("> /dev/null git push", "git push"), ("zsh +o x -c 'ls; rm -rf /x'", "rm -r"),
        // I4: non-ASCII command names (U+017F folds to "s" on case-insensitive lookup).
        ("\u{17F}sh host", "non-ASCII command name"), ("\u{17F}udo -s", "non-ASCII command name"),
        ("r\u{17F}ync a b", "non-ASCII command name"), ("p\u{17F}ql -c 'drop table x'", "non-ASCII command name"),
        ("echo hi | \u{17F}h", "non-ASCII command name"), ("env /usr/b\u{ED}n/git status", "non-ASCII command name"),
        // I5: option values between escalate pattern tokens.
        ("git --attr-source HEAD push --force origin main", "git push"), ("gh pr -R o/r create", "gh pr create"),
        ("gh pr --repo o/r merge 1", "gh pr merge"), ("gh --repo o/r pr merge 1", "gh pr merge"),
        ("npm --registry x publish", "npm publish"), ("pnpm -w ws publish", "pnpm publish"),
        ("yarn --tag next --otp 1 publish", "yarn publish"), ("npm --dry-run --tag next publish", "npm publish"), ("npm --workspace publish publish", "npm publish"),
        ("git --bogus status", "unknown git option"), ("git --bogus=1 push", "unknown git option"),
        // I6: shells reading their script from stdin.
        ("echo 'git push' | sh", "shell reads stdin"), ("echo 'git push' | sh -", "shell reads stdin"),
        ("echo 'git push' | sh /dev/stdin", "shell reads stdin"), ("echo 'git push' | sh /dev/fd/0", "shell reads stdin"),
        ("echo x | bash /DEV/STDIN", "shell reads stdin"), ("curl x | bash -s", "shell reads stdin"),
        ("zsh --emulate csh -c 'git push'", "git push"), ("zsh --emulate=sh -c 'git push'", "git push"),
        // Round 2, B4: the stdin operand is standardised first.
        ("echo 'git push' | sh //dev/stdin", "shell reads stdin"), ("echo 'git push' | sh /./dev/stdin", "shell reads stdin"),
        ("echo 'git push' | sh /tmp/../dev/fd/0", "shell reads stdin"), ("echo x | sh /dev", "shell reads stdin"),
        ("echo 'git push' | sh ../../../../../../dev/stdin", "shell reads stdin"),
        ("echo 'git push' | sh ./x/../../dev/stdin", "shell reads stdin"),
        // B5: folded names in the argument scan.
        ("echo x | xargs \u{17F}udo ls", "sudo"), ("echo x | xargs \u{17F}sh host", "non-ASCII command name"),
        ("echo x | xargs \u{FF53}\u{FF53}\u{FF48} host", "non-ASCII command name"),
    ] as [(String, String)])
    func escalatesListedCommands(_ command: String, _ reason: String) {
        #expect(bash(command) == .escalate(reason: reason))
    }

    @Test(arguments: [
        "echo $(date)", "$X push", "=git push", "env -S 'git push'", "env -iS 'git push'", "env --split='git push'",
        "env -$X git", "if true; then ls; fi", "{ ls; }", "! ls", "nice -n",
        "git -C", "bash -c", "bash -c \"$X\"", "bash -c '$(x)'", "bash -o", "bash --rcfile", "xargs bash -c",
        "ls\u{0}", "cat $(true)x",
    ])
    func escalatesUnparseableShell(_ command: String) {
        #expect(bash(command) == .escalate(reason: "unparseable shell"))
    }

    @Test func escalateWinsOverAllow() {
        #expect(bash("ls; git push") == .escalate(reason: "git push"))
        #expect(bash("git status && git push") == .escalate(reason: "git push"))
    }

    @Test func missingOrInvalidCommandEscalates() {
        let engine = RuleEngine(home: "/Users/tester")
        for input: JSONValue in [.null, .object([:]), .object(["command": .number(1)])] {
            #expect(engine.evaluate(toolName: "Bash", toolInput: input, projectRoot: anyRoot)
                == .escalate(reason: "unparseable shell"))
        }
    }

    @Test func overlongCommandEscalates() {
        let limit = RuleEngine.maxCommandLength
        #expect(bash("ls" + String(repeating: " ", count: limit - 2)) == .allow(rule: "ls"))
        #expect(bash("ls" + String(repeating: " ", count: limit - 1)) == .escalate(reason: "command too long"))
    }

    @Test func boundsTheArgumentScan() {
        func names(_ count: Int) -> String { "cd" + String(repeating: " rm", count: count) }
        #expect(bash(names(RuleEngine.maxScanStarts)) == .undecided)
        #expect(bash(names(RuleEngine.maxScanStarts + 1)) == .escalate(reason: "unparseable shell"))
        // Adversarial input near the length cap stays fast.
        let start = ContinuousClock.now
        _ = bash(String(repeating: "rm ", count: 5_000))
        _ = bash(String(repeating: "cd x ", count: 3_000))
        #expect(ContinuousClock.now - start < .seconds(2))
    }

    @Test func limitsShellNesting() {
        func nest(_ levels: Int) -> String {
            (0..<levels).reduce("ls") { inner, _ in "bash -c " + quoted(inner) }
        }
        #expect(bash(nest(CommandNormalizer.maxDepth)) == .allow(rule: "ls"))
        #expect(bash(nest(CommandNormalizer.maxDepth + 1)) == .escalate(reason: "unparseable shell"))
    }

    @Test func honoursACustomPolicy() {
        let policy = Policy(
            allowCommands: [
                CommandPattern(name: "empty", argv: []),
                CommandPattern(name: "deploy", argv: ["deploy", "*", "staging*"], rest: .none),
            ],
            escalateCommands: [
                CommandPattern(name: "never", argv: []),
                CommandPattern(name: "deploy prod", argv: ["deploy", "prod"]),
            ]
        )
        #expect(bash("deploy now staging-2", policy: policy) == .allow(rule: "deploy"))
        #expect(bash("deploy now staging extra", policy: policy) == .undecided)
        #expect(bash("deploy now", policy: policy) == .undecided)
        #expect(bash("deploy now prod", policy: policy) == .undecided)
        #expect(bash("deploy -f prod", policy: policy) == .escalate(reason: "deploy prod"))
        #expect(bash("ls", policy: policy) == .undecided)
        #expect(bash("sudo ls", policy: policy) == .undecided)
        #expect(Policy.default.allowCommands.count > 30)
    }
}

/// A temporary project directory beside an "outside" directory.
private struct Sandbox {
    let base: URL
    var project: URL { base.appendingPathComponent("project") }
    var outside: URL { base.appendingPathComponent("outside") }

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("mccore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: project.appendingPathComponent("src/main.swift"))
    }

    func path(_ relative: String) -> String { project.path + "/" + relative }

    func link(_ relative: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: path(relative), withDestinationPath: target)
    }

    func edit(_ path: String?, tool: String = "Edit", key: String = "file_path", root: URL? = nil) -> RuleOutcome {
        let input: JSONValue = path.map { .object([key: .string($0)]) } ?? .object([:])
        return RuleEngine(home: "/Users/tester").evaluate(toolName: tool, toolInput: input, projectRoot: root ?? project)
    }

    func remove() {
        try? FileManager.default.removeItem(at: base)
    }
}

@Suite struct RuleEngineEditTests {
    private let inside = RuleOutcome.allow(rule: "edit-in-project")
    private let outside = RuleOutcome.escalate(reason: "edit outside project")
    private let invalid = RuleOutcome.escalate(reason: "invalid edit path")

    @Test(arguments: ["Edit", "Write", "MultiEdit"])
    func allowsEditsInsideTheProject(_ tool: String) throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(box.path("src/main.swift"), tool: tool) == inside)
        #expect(box.edit(box.path("new/dir/file.swift"), tool: tool) == inside)
        #expect(box.edit(box.path("./src/../src//x.swift"), tool: tool) == inside)
    }

    @Test func handlesNotebookEdit() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(box.path("a.ipynb"), tool: "NotebookEdit", key: "notebook_path") == inside)
        #expect(box.edit(box.outside.path + "/a.ipynb", tool: "NotebookEdit", key: "notebook_path") == outside)
        #expect(box.edit(box.path("a.ipynb"), tool: "NotebookEdit", key: "file_path") == invalid)
    }

    @Test func escalatesEditsOutsideTheProject() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(box.outside.path + "/x") == outside)
        #expect(box.edit(box.path("../outside/x")) == outside)
        #expect(box.edit(box.path("src/../../outside/x")) == outside)
        #expect(box.edit(box.path("new/../../outside/x")) == outside)
        #expect(box.edit(box.project.path) == outside)
        #expect(box.edit(box.project.path + "2/x") == outside)
        #expect(box.edit("/etc/hosts") == outside)
    }

    @Test func followsSymlinks() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(at: box.outside.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try box.link("escape", to: box.outside.path)
        try box.link("relative-escape", to: "../outside")
        try box.link("sub-escape", to: box.outside.path + "/sub")
        try box.link("internal", to: "src")
        try box.link("dangling", to: box.outside.path + "/missing")
        #expect(box.edit(box.path("escape/x")) == outside)
        #expect(box.edit(box.path("escape")) == outside)
        #expect(box.edit(box.path("relative-escape/x")) == outside)
        #expect(box.edit(box.path("sub-escape/../x")) == outside)
        #expect(box.edit(box.path("new/../escape/x")) == outside)
        #expect(box.edit(box.path("dangling")) == outside)
        #expect(box.edit(box.path("internal/x.swift")) == inside)
        let rootViaLink = box.base.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: rootViaLink, withDestinationURL: box.project)
        #expect(box.edit(box.path("src/x"), root: rootViaLink) == inside)
        #expect(box.edit(rootViaLink.path + "/src/x") == inside)
    }

    @Test func escalatesUnresolvablePaths() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.link("loop-a", to: "loop-b")
        try box.link("loop-b", to: "loop-a")
        #expect(box.edit(box.path("loop-a/x")) == invalid)
        #expect(box.edit(box.path("src/main.swift/x")) == invalid)
        let badTarget: [CChar] = [CChar(bitPattern: 0xFF), 0]
        #expect(symlink(badTarget, box.path("bad-name")) == 0)
        #expect(box.edit(box.path("bad-name/x")) == invalid)

        let locked = box.project.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(box.edit(locked.path + "/sub/x") == invalid)
        #expect(box.edit(box.path("src/x"), root: locked.appendingPathComponent("sub")) == invalid)
    }

    @Test(arguments: [
        ".git/config", ".git/hooks/pre-commit", ".GIT/config", ".Git/HEAD", "sub/.git", "sub/.git/config",
        ".claude/settings.json", ".Claude/settings.local.json", ".CLAUDE/agents/x.md", ".husky/pre-commit",
        ".vscode/tasks.json", ".idea/workspace.xml", ".github/workflows/ci.yml", ".GitHub/Workflows/ci.yml",
        "a/.github/workflows/x.yml", ".mcp.json", ".MCP.json", "sub/.envrc", ".npmrc", ".yarnrc", ".yarnrc.yml",
        ".gitattributes", ".gitmodules", ".tool-versions", ".nvmrc", "\u{FF0E}git/config", ".\u{FF27}IT/config", ".hu\u{17F}ky/pre-commit",
        // Round 2, B2: the files that make a directory a (bare) git repository.
        "HEAD", "commondir", "gitdir", "packed-refs", "FETCH_HEAD", "ORIG_HEAD", "sub/head", "Packed-Refs", "a/b/Orig_Head",
    ])
    func escalatesEditsToControlFiles(_ relative: String) throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(box.path(relative)) == .escalate(reason: "edit to control file"))
    }

    @Test func controlFilesAreFoundThroughSymlinksAndNotOverMatched() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.path(".git"), withIntermediateDirectories: true)
        try box.link("cfg", to: ".git")
        #expect(box.edit(box.path("cfg/config")) == .escalate(reason: "edit to control file"))
        for allowed in [".github/README.md", ".gitignore", "workflows/x.yml", "github/workflows/x", "git/config", ".envrc.example", "HEAD.md", "src/header.h", "refs/x"] {
            #expect(box.edit(box.path(allowed)) == inside, "\(allowed)")
        }
    }

    @Test func escalatesInvalidInput() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(nil) == invalid)
        #expect(RuleEngine(home: "/Users/tester").evaluate(toolName: "Write", toolInput: .object(["file_path": .number(1)]), projectRoot: box.project) == invalid)
        #expect(RuleEngine(home: "/Users/tester").evaluate(toolName: "Write", toolInput: .string("x"), projectRoot: box.project) == invalid)
        #expect(box.edit("src/main.swift") == invalid)
        #expect(box.edit("") == invalid)
        #expect(box.edit("~/x") == invalid)
        #expect(box.edit(box.path("a\u{0}b")) == invalid)
        let webRoot = try #require(URL(string: "https://example.com/"))
        #expect(box.edit("/x", root: webRoot) == invalid)
    }
}

/// Round 2, B2: read-only git runs repository config, so it is allowed only from
/// the project root of a project whose `.git` is a real directory or gitfile.
@Suite struct RuleEngineGitContextTests {
    private func run(_ command: String, root: URL, cwd: URL?) -> RuleOutcome {
        RuleEngine(home: "/Users/tester").evaluate(toolName: "Bash", toolInput: .object(["command": .string(command)]), projectRoot: root, cwd: cwd)
    }

    @Test func plantedBareRepositoryDoesNotUnlockGitStatus() throws {
        let box = try Sandbox()
        defer { box.remove() }
        // The plant sequence: HEAD is a control file, so it already needs the user.
        #expect(box.edit(box.path("HEAD")) == .escalate(reason: "edit to control file"))
        #expect(box.edit(box.path("objects/x")) == .allow(rule: "edit-in-project"))
        try Data("ref: refs/heads/main\n".utf8).write(to: box.project.appendingPathComponent("HEAD"))
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent("objects"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent("refs"), withIntermediateDirectories: true)
        #expect(run("git status", root: box.project, cwd: box.project) == .undecided)
        #expect(run("git log --oneline", root: box.project, cwd: box.project) == .undecided)
    }

    @Test func requiresCwdAtTheRootOfARealRepository() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let web = try #require(URL(string: "https://example.com/"))
        #expect(run("git status", root: box.project, cwd: nil) == .undecided)
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(run("git status", root: box.project, cwd: box.project) == .allow(rule: "git status"))
        #expect(run("git branch; git rev-parse HEAD", root: box.project, cwd: box.project) == .allow(rule: "git branch"))
        #expect(run("git status", root: box.project, cwd: nil) == .undecided)
        #expect(run("git status", root: box.project, cwd: box.project.appendingPathComponent("src")) == .undecided)
        #expect(run("git status", root: box.project, cwd: box.outside) == .undecided)
        #expect(run("git status", root: box.project, cwd: web) == .undecided)
        #expect(run("git status", root: web, cwd: box.project) == .undecided)
        #expect(run("git status", root: box.project, cwd: URL(fileURLWithPath: box.project.path + "/src/..")) == .allow(rule: "git status"))
        let rootLink = box.base.appendingPathComponent("root-link")
        try FileManager.default.createSymbolicLink(at: rootLink, withDestinationURL: box.project)
        #expect(run("git status", root: box.project, cwd: rootLink) == .allow(rule: "git status"))
        // Other commands do not depend on cwd, except reads of it (F6).
        #expect(run("ls", root: box.project, cwd: nil) == .undecided)
        #expect(run("pwd", root: box.project, cwd: nil) == .allow(rule: "pwd"))
        #expect(run("git push", root: box.project, cwd: nil) == .escalate(reason: "git push"))
    }

    /// Round 3: a gitfile counts only when its `gitdir:` lies outside the project;
    /// inside it (but outside `.git`) the repository config would be agent-editable.
    @Test func acceptsAGitfileOnlyWhenItsGitdirIsOutsideTheProject() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let gitfile = box.project.appendingPathComponent(".git")
        func expect(_ contents: String, _ outcome: RuleOutcome, sourceLocation: SourceLocation = #_sourceLocation) throws {
            try Data(contents.utf8).write(to: gitfile)
            #expect(run("git status", root: box.project, cwd: box.project) == outcome, sourceLocation: sourceLocation)
        }
        try FileManager.default.createDirectory(at: box.outside.appendingPathComponent("repo.git"), withIntermediateDirectories: true)
        try expect("gitdir: \(box.outside.path)/repo.git\n", .allow(rule: "git status"))
        try expect("gitdir: ../outside/repo.git", .allow(rule: "git status"))
        try expect("gitdir: sub/repo\n", .undecided)
        try expect("gitdir: \(box.project.path)/src\n", .undecided)
        try expect("gitdir: ./\n", .undecided)
        try expect("gitdir: \n", .undecided)
        try expect("not a gitfile\n", .undecided)
        try expect("", .undecided)
        try box.link("escape", to: box.outside.path)
        try expect("gitdir: escape/repo.git\n", .allow(rule: "git status"))
        try expect("gitdir: \(box.outside.path)/missing.git\n", .undecided)
        try Data("x".utf8).write(to: box.outside.appendingPathComponent("plain-file"))
        try expect("gitdir: \(box.outside.path)/plain-file\n", .undecided)
        try box.link("inward", to: box.project.path + "/src")
        try expect("gitdir: \(box.outside.path)/../project/src\n", .undecided)
        try expect("gitdir: inward\n", .undecided)
        try box.link("loop-a", to: "loop-b")
        try box.link("loop-b", to: "loop-a")
        try expect("gitdir: loop-a/x\n", .undecided)
        try FileManager.default.removeItem(at: gitfile)
        try Data([0x67, 0x69, 0x74, 0x64, 0x69, 0x72, 0x3A, 0x20, 0xFF]).write(to: gitfile)
        #expect(run("git status", root: box.project, cwd: box.project) == .undecided)
    }

    /// Round 4: git strips only trailing `\n`/`\r` from the whole gitfile and uses the
    /// rest literally, so `gitdir: .. ` names an in-project `.. ` directory, not the
    /// parent. Any target git might read differently is not trusted.
    @Test func parsesTheGitfileTargetByteForByteLikeGit() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let gitfile = box.project.appendingPathComponent(".git")
        func expect(_ bytes: [UInt8], _ outcome: RuleOutcome, sourceLocation: SourceLocation = #_sourceLocation) throws {
            try Data(bytes).write(to: gitfile)
            #expect(run("git status", root: box.project, cwd: box.project) == outcome, sourceLocation: sourceLocation)
        }
        func expect(_ contents: String, _ outcome: RuleOutcome, sourceLocation: SourceLocation = #_sourceLocation) throws {
            try expect(Array(contents.utf8), outcome, sourceLocation: sourceLocation)
        }
        let allowed = RuleOutcome.allow(rule: "git status")
        for dir in [".. ", "..\t", "..\u{00A0}"] {
            try FileManager.default.createDirectory(at: box.project.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try expect("gitdir: .. \n", .undecided)
        try expect("gitdir: ..\t\n", .undecided)
        try expect("gitdir: ..\u{00A0}\n", .undecided)
        try expect("gitdir:  ..\n", .undecided)
        try expect("gitdir: ..\n/inner\n", .undecided)
        try expect("gitdir: ..\u{0}\n", .undecided)
        try expect("gitdir: \(box.outside.path)/a b\n", .undecided)
        try expect("gitdir:..\n", .undecided)
        try expect(" gitdir: ..\n", .undecided)
        try expect("gitdir: ..\r\n", allowed)
        try expect("gitdir: ..\n\r\n\n", allowed)
        try expect("gitdir: ..", allowed)
        try expect("gitdir: sub/repo\r\n", .undecided)
        try expect("gitdir: \r\n", .undecided)
        try expect("gitdir: ", .undecided)
        try expect([0x67, 0x69, 0x74, 0x64, 0x69, 0x72, 0x3A, 0x20, 0x2E, 0x2E, 0xC3, 0x0A], .undecided)
        try FileManager.default.createDirectory(at: box.outside.appendingPathComponent("repo.git"), withIntermediateDirectories: true)
        try expect("gitdir: \(box.outside.path)/repo.git\n", allowed)
        try FileManager.default.createDirectory(at: box.outside.appendingPathComponent("x_y-z~1/.git"), withIntermediateDirectories: true)
        try expect("gitdir: ../outside/x_y-z~1/.git\n", allowed)
    }

    @Test func acceptsAGitfileButNotASymlinkedGitDirectory() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try Data("gitdir: \(box.outside.path)\n".utf8).write(to: box.project.appendingPathComponent(".git"))
        #expect(run("git status", root: box.project, cwd: box.project) == .allow(rule: "git status"))
        try FileManager.default.removeItem(at: box.project.appendingPathComponent(".git"))
        try box.link(".git", to: box.outside.path)
        #expect(run("git status", root: box.project, cwd: box.project) == .undecided)
    }

    @Test func unresolvableCwdIsUndecided() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let locked = box.project.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(run("git status", root: box.project, cwd: locked.appendingPathComponent("sub")) == .undecided)
        #expect(run("git status", root: locked.appendingPathComponent("sub"), cwd: box.project) == .undecided)
    }
}

/// Round 5: APFS is case- and normalization-insensitive and has firmlinks, so
/// "inside the project" is decided by file identity (st_dev, st_ino), not path bytes.
@Suite struct RuleEngineFileIdentityTests {
    private let allowed = RuleOutcome.allow(rule: "git status")

    private func status(root: URL) -> RuleOutcome {
        RuleEngine(home: "/Users/tester").evaluate(toolName: "Bash", toolInput: .object(["command": .string("git status")]), projectRoot: root, cwd: root)
    }

    private func writeGitfile(_ target: String, in root: URL) throws {
        try Data("gitdir: \(target)\n".utf8).write(to: root.appendingPathComponent(".git"))
    }

    private func realPath(_ url: URL) throws -> String {
        let resolved = try #require(realpath(url.path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func caseVariantsOfTheProjectAreInside() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent("inner"), withIntermediateDirectories: true)
        for target in ["../PROJECT/inner", "../Project/inner", "../project/INNER", box.project.path.uppercased() + "/INNER"] {
            try writeGitfile(target, in: box.project)
            #expect(status(root: box.project) == .undecided, "\(target)")
        }
        try writeGitfile("../project/inner", in: box.project)
        #expect(status(root: box.project) == .undecided)
    }

    @Test func privateAndFirmlinkPrefixesOfTheProjectAreInside() throws {
        let box = try Sandbox()
        defer { box.remove() }
        try FileManager.default.createDirectory(at: box.project.appendingPathComponent("inner"), withIntermediateDirectories: true)
        let real = try realPath(box.project)
        for target in [real.uppercased() + "/inner", "/System/Volumes/Data" + real + "/inner"] {
            try #require(FileManager.default.fileExists(atPath: target))
            try writeGitfile(target, in: box.project)
            #expect(status(root: box.project) == .undecided, "\(target)")
        }
    }

    @Test func normalizationVariantOfTheProjectIsInside() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mccore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let basePath = try { () throws -> String in
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            return try realPath(base)
        }()
        let nfd = basePath + "/proje\u{0301}ct"
        let nfc = basePath + "/proj\u{00E9}ct"
        #expect(mkdir(nfd, 0o755) == 0)
        #expect(mkdir(nfd + "/inner", 0o755) == 0)
        #expect(symlink(nfc + "/inner", nfd + "/link") == 0)
        let root = URL(fileURLWithPath: nfd)
        try #require(Array(root.path(percentEncoded: false).utf8).starts(with: Array(nfd.utf8)))
        try writeGitfile("link", in: root)
        #expect(status(root: root) == .undecided)
    }

    @Test func realWorktreeWithAnOutsideGitdirIsARepository() throws {
        let box = try Sandbox()
        defer { box.remove() }
        let main = box.outside.appendingPathComponent("main")
        let worktree = box.base.appendingPathComponent("wt")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        try git(["init", "-q"], in: main)
        try git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "x"], in: main)
        try git(["worktree", "add", "-q", worktree.path], in: main)
        #expect(status(root: worktree) == allowed)
    }

    @Test func editsAreInsideOnlyByBytesAndIdentity() throws {
        let box = try Sandbox()
        defer { box.remove() }
        #expect(box.edit(box.path("src/main.swift")) == .allow(rule: "edit-in-project"))
        #expect(box.edit(box.path("new/file.swift")) == .allow(rule: "edit-in-project"))
        #expect(box.edit(box.base.path + "/OUTSIDE/x") == .escalate(reason: "edit outside project"))
        #expect(box.edit(box.base.path + "/Outside/../OUTSIDE/x") == .escalate(reason: "edit outside project"))
        #expect(box.edit(box.base.path + "/PROJECT/src/main.swift") == .escalate(reason: "edit outside project"))
        let missingRoot = box.base.appendingPathComponent("missing")
        #expect(box.edit(missingRoot.path + "/x", root: missingRoot) == .escalate(reason: "invalid edit path"))
    }

    private func git(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}
