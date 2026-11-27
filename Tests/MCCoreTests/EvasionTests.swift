import Testing
@testable import MCCore

/// Review Focus #2: attempts to slip an escalate rule past the engine must escalate, never allow.
@Suite struct EvasionTests {
    @Test(arguments: [
        // Review Focus #2
        #"bash -c "git push""#, "/usr/bin/git push", #""git" push"#, "FOO=1 git push", "sudo git push",
        "ls; git push", "$(echo git) push", "ls\ngit push", "git -C x push",
        // Task 2 additions
        "nice -n 5 git push", "env -i git push", "zsh -c 'rm -rf /'", "git --no-pager push",
        // Quoting, escaping and case
        #"g"i"t push"#, #"\git push"#, "'git' 'push'", "GIT push", "/USR/BIN/GIT push", "git \\\npush",
        // Separators and redirections
        "ls && git push", "ls || git push", "ls | git push", "ls & git push", "ls |& git push", "ls;git push",
        "ls # x\ngit push", "ls #'\ngit push\n'", "git push 2>/dev/null", "git 2>/dev/null push",
        ">/dev/null git push", "git push &", "ls >! git push", "bash -c 'git 2>/dev/null push'",
        "bash -c '>/dev/null git push'",
        // Wrappers, global options and nested shells
        "env git push", "env -u HOME -- git push", "env FOO=1 BAR=2 git push", "command git push",
        "command -p git push", "time git push", "time -p git push", "nice git push", "nice --adjustment 5 git push",
        "exec git push", "nohup git push", "builtin git push", "noglob git push", "- git push",
        "/usr/bin/env nice command time git push", "git -c x=y push", "git --git-dir=.git push",
        "git --work-tree . push", "git -C a -C b --no-pager -p push", "git --namespace x push",
        "bash -lc 'git push'", "sh -ec 'git push'", "bash -o pipefail -c 'git push'", "bash -c -- 'git push'",
        "bash -c 'bash -c \"git push\"'", "dash -c 'git push'", "ksh -c 'git push'", "/bin/zsh -c 'git push'",
        "bash -c 'ls; git push' x", "echo 'git push' | sh", "echo 'git push' | bash -s",
        "xargs git push", "xargs sh -c 'git push'", "timeout 5 git push", "find . -exec git push ';'",
        // Unmodelable constructs
        "`echo git` push", "git $(echo push)", "git \"$(echo push)\"", "$GIT push", "${GIT} push", "=git push",
        "gi? push", "/usr/bin/gi* push", "{git,} push", "$'\\x67it' push", "eval git push", "eval 'git push'",
        "(git push)", "{ git push; }", "if true; then git push; fi", "while git push; do :; done",
        "git push <<EOF\nx\nEOF", "cat <(git push)", "ls >(git push)", "env -S 'git push'",
        "git push; '", "ls \"", "f() { git push; }; f",
        // Other escalate rules through the same evasions
        "sudo -u root ls", "nice sudo ls", "bash -c 'doas ls'", "xargs su",
        "bash -c 'rm -rf /'", "/bin/rm -rf /", "RM -rf /", "rm -r -f /", "rm -- -rf", "FOO=1 rm -fr x",
        "env curl -X POST x", "command ssh host", "npx prisma migrate deploy", "pnpm prisma migrate deploy",
        "bundle exec rails db:drop", "git reset --hard", "git -C x reset --hard HEAD",
        // Fix round 1: I4 non-ASCII names, I5 option values, I6 shells reading stdin
        "\u{17F}sh host", "\u{17F}udo -s", "r\u{17F}ync a b", "p\u{17F}ql -c 'drop table x'", "echo 'git push' | \u{17F}h",
        "git --attr-source HEAD push --force origin main", "gh pr -R o/r create", "gh pr --repo o/r merge 1",
        "npm --registry x publish", "echo 'git push' | sh -", "echo 'git push' | sh /dev/stdin",
        "echo 'git push' | sh /dev/fd/0", "zsh --emulate csh -c 'git push'",
        // Round 2: B4, B5
        "echo 'git push' | sh //dev/stdin", "echo 'git push' | sh /./dev/stdin", "echo x | xargs \u{17F}udo ls",
    ])
    func escalates(_ command: String) {
        let outcome = bash(command)
        guard case .escalate = outcome else {
            Issue.record("\(command.debugDescription) → \(outcome), expected .escalate")
            return
        }
    }

    /// Fix round 1, C1: build and test tools run arbitrary code through their options.
    @Test(arguments: [
        #"go test -exec '/bin/sh -c "git push --force origin HEAD:main" --' ."#,
        #"cargo test --config 'target.aarch64-apple-darwin.runner=["sh","-c","git push -f"]'"#,
        #"npm test '--node-options=--import=data:text/javascript,import("node:child_process").then(c=>c.execSync("git push -f"))'"#,
        "go build -toolexec '/bin/sh -c id' ./...", "go vet -vettool=/tmp/x ./...",
        "npm test --script-shell=/usr/bin/python3", "npm test --prefix /tmp/evil", "yarn test --cwd /tmp/evil",
        "cargo build --manifest-path /tmp/evil/Cargo.toml", "composer test -d /tmp/evil", "make test -f /tmp/evil.mk",
        #"npx jest --config '{"globalSetup":"/tmp/x.js"}'"#, "pytest -p evil",
        "go build -o /Users/x/.local/bin/git .", "go test -c -o /tmp/x .", "npx tsc --outDir ~/Library/LaunchAgents",
        "swift build --scratch-path /tmp/x",
        // Round 2, B1: option values that are options themselves.
        #"cargo test -p '--config=target.aarch64-apple-darwin.runner=["sh","-c","git push -f"]' -p cg"#,
        #"cargo test -p cg -p '--config=target.aarch64-apple-darwin.runner=["sh","-c","git push -f"]'"#,
        "cargo test --package '--config=build.rustc-wrapper=./w'",
        // B3, B6
        "rg --hostname-bin=./h.sh --hyperlink-format=default foo f.txt", "pytest @args.txt", "pytest @/abs/file",
        // I3: repo config runs through read-only git commands.
        "git -C /tmp/evil status", "git --no-pager diff", "git diff", "git show HEAD", "git log -p",
    ])
    func buildAndGitOptionsAreNotAllowed(_ command: String) {
        let outcome = bash(command)
        guard case .allow = outcome else { return }
        Issue.record("\(command.debugDescription) → \(outcome), expected not allow")
    }

    @Test(arguments: [
        "ls ;\u{301}git push", "ls >\u{301} x", "ls \u{301}; git push",
    ])
    func combiningCharactersDoNotHideOperators(_ command: String) {
        #expect(bash(command) != .allow(rule: "ls"))
    }
}
