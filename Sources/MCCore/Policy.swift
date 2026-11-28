/// A test on one argument of a command, used by `ArgumentRule`.
public enum ArgumentMatcher: Sendable, Equatable {
    /// The argument equals the string.
    case exact(String)
    /// The argument starts with the string.
    case prefix(String)
    /// A single-dash cluster (`-rf`) holding any of these letters.
    case shortFlag(String)
    /// The long option (`--force`), an abbreviation of it of at least three characters
    /// (`--fo`), or either form followed by `=value`.
    case longFlag(String)
    /// The value of `-<short>` (separate, or attached anywhere in a cluster) or of
    /// `--<long>` (separate, `=value`, or abbreviated) contains any of the strings,
    /// compared case-insensitively.
    case optionValue(short: Character, long: String, containing: [String])
}

/// What must hold for the arguments after a pattern's `argv`.
public enum ArgumentRule: Sendable, Equatable {
    /// Anything may follow.
    case any
    /// Nothing may follow.
    case none
    /// No argument may match any of the matchers.
    case forbidding([ArgumentMatcher])
    /// At least one argument must match one of the matchers.
    case requiring([ArgumentMatcher])
    /// Every argument must come from a closed set (allow patterns for tools whose
    /// options can run code or write outside the project).
    case closed(ClosedArguments)
}

/// A test on an option value or an operand.
public enum ValueCheck: Sendable, Equatable {
    /// Any value.
    case any
    /// One of these exactly.
    case oneOf([String])
    /// Not starting with `-`.
    case nonOption
    /// Non-empty, not starting with `/`, `~`, `-` or `@`, and with no `..` component.
    case relativePath
    /// A `relativePath` holding `/` or `.`, so it cannot be a subcommand name.
    case testPath
    /// `<option>=<digits>`, such as `--test-threads=4`.
    case numberedOption(String)
    /// Any of the checks.
    case anyOf([ValueCheck])
}

/// The arguments a tool may take when it is allowed without asking.
///
/// An option with a value (`valueFlags`) takes the next token or `=value`; the value
/// may never start with `-`, so an option cannot smuggle another option in. A
/// single-dash cluster (`-qx`) is accepted when every letter is a flag. After a
/// bare `--`, only `doubleDashOperands` may follow (nothing when it is `nil`).
public struct ClosedArguments: Sendable, Equatable {
    public var flags: Set<String>
    public var valueFlags: [String: ValueCheck]
    public var operands: ValueCheck?
    public var doubleDashOperands: ValueCheck?
    /// Flags that must be present.
    public var required: [String]
    /// Accept `-<digits>` (`git log -5`).
    public var allowsNumericFlag: Bool
    /// Value options that may end a cluster with ASCII digits attached (`-A1`, `-rnA1`).
    public var attachedCountFlags: Set<String>

    public init(
        flags: Set<String> = [], valueFlags: [String: ValueCheck] = [:], operands: ValueCheck? = nil,
        doubleDashOperands: ValueCheck? = nil, required: [String] = [], allowsNumericFlag: Bool = false,
        attachedCountFlags: Set<String> = []
    ) {
        self.attachedCountFlags = attachedCountFlags
        self.flags = flags
        self.valueFlags = valueFlags
        self.operands = operands
        self.doubleDashOperands = doubleDashOperands
        self.required = required
        self.allowsNumericFlag = allowsNumericFlag
    }
}

/// A command shape the rules engine recognises.
///
/// `argv` is matched after normalisation. Its first token is compared with the
/// lower-cased basename of the executable. `"*"` matches any one token, and a token
/// ending in `*` matches by prefix (`"migrate*"`). An empty `argv` never matches.
///
/// Allow patterns match `argv` as an exact prefix. Escalate patterns match
/// case-insensitively and may skip option tokens (starting with `-`) between their
/// tokens, so `npm --access=public publish` still matches `npm publish`.
public struct CommandPattern: Sendable, Equatable {
    public let name: String
    public let argv: [String]
    public let rest: ArgumentRule
    /// Escalate only: the command matches wherever its name appears as a word.
    public let matchesAnywhere: Bool

    public init(name: String, argv: [String], rest: ArgumentRule = .any, matchesAnywhere: Bool = false) {
        self.name = name
        self.argv = argv
        self.rest = rest
        self.matchesAnywhere = matchesAnywhere
    }
}

/// The allow and escalate command lists used for `Bash` tool calls.
public struct Policy: Sendable, Equatable {
    public let allowCommands: [CommandPattern]
    public let escalateCommands: [CommandPattern]

    public init(allowCommands: [CommandPattern], escalateCommands: [CommandPattern]) {
        self.allowCommands = allowCommands
        self.escalateCommands = escalateCommands
    }

    public static let `default` = Policy(allowCommands: defaultAllow, escalateCommands: defaultEscalate)
}

private func pattern(_ argv: String, _ rest: ArgumentRule = .any) -> CommandPattern {
    CommandPattern(name: argv, argv: argv.split(separator: " ").map(String.init), rest: rest)
}

/// One pattern per `<prefix> <word>` for each word, all with the same argument rule.
private func patterns(_ prefixes: [String], _ words: [String], _ rest: ArgumentRule = .any) -> [CommandPattern] {
    prefixes.flatMap { prefix in words.map { pattern("\(prefix) \($0)", rest) } }
}

/// `git diff|log|show` without options that write files or run external diff/textconv drivers.
private func gitHistory(requiring required: [String]) -> ArgumentRule {
    .closed(ClosedArguments(
        flags: ["--stat", "--oneline", "--name-only", "--name-status", "--no-ext-diff", "--no-textconv", "--cached", "--staged"],
        valueFlags: ["-n": .any], operands: .nonOption, doubleDashOperands: .relativePath, required: required,
        allowsNumericFlag: true
    ))
}

/// ripgrep options that only select, format or count matches (`--pre` and
/// `--hostname-bin` run programs, `-z` runs decompressors, so they are not here).
private let ripgrep = ArgumentRule.closed(ClosedArguments(
    flags: [
        "-n", "-N", "-i", "-S", "-s", "-w", "-x", "-v", "-l", "-c", "-o", "-F", "-u", "-U", "-H", "-I", "-L",
        "--hidden", "--no-ignore", "--files", "--json", "--count", "--line-number", "--no-line-number",
        "--ignore-case", "--smart-case", "--case-sensitive", "--fixed-strings", "--word-regexp", "--line-regexp",
        "--invert-match", "--files-with-matches", "--files-without-match", "--only-matching", "--no-heading",
        "--heading", "--vimgrep", "--multiline", "--follow", "--stats",
    ],
    valueFlags: [
        "-A": .any, "-B": .any, "-C": .any, "-m": .any, "-g": .any, "-t": .any, "-T": .any, "-e": .any,
        "--after-context": .any, "--before-context": .any, "--context": .any, "--max-count": .any, "--glob": .any,
        "--type": .any, "--type-not": .any, "--regexp": .any, "--color": .any, "--sort": .any, "--max-depth": .any,
    ],
    operands: .nonOption, doubleDashOperands: .any
))

/// grep options that only select, format or count matches. `-R`, `-S`, `-O` and
/// `--dereference-*` follow symlinks, `-f`/`--file` read another file, so none is here.
private let grep = ArgumentRule.closed(ClosedArguments(
    flags: ["-r", "-n", "-i", "-l", "-L", "-c", "-w", "-x", "-v", "-E", "-F", "-H", "-h", "-s", "-q"],
    valueFlags: [
        "-A": .any, "-B": .any, "-C": .any, "-e": .any,
        "--include": .any, "--exclude": .any, "--exclude-dir": .any, "--color": .oneOf(["never"]),
    ],
    operands: .any, doubleDashOperands: .any, attachedCountFlags: ["-A", "-B", "-C"]
))

private let defaultAllow: [CommandPattern] =
    ["ls", "cat", "head", "tail", "wc", "pwd", "echo", "which"].map { pattern($0) }
    + [
        pattern("grep", grep),
        pattern("rg", ripgrep),
        pattern("find", .forbidding(
            ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fls", "-fprint", "-fprint0", "-fprintf"].map(ArgumentMatcher.exact)
        )),
        pattern("git status"), pattern("git diff", gitHistory(requiring: ["--no-ext-diff"])),
        pattern("git log", gitHistory(requiring: [])), pattern("git show", gitHistory(requiring: ["--no-ext-diff"])),
        pattern("git branch", .none), pattern("git branch --list", .forbidding([.prefix("-")])), pattern("git rev-parse"),
    ]
    + patterns(["swift"], ["build", "test"], .closed(ClosedArguments(
        flags: ["--parallel", "-v", "--verbose", "--enable-code-coverage"],
        valueFlags: ["-c": .oneOf(["debug", "release"]), "--filter": .any, "--skip": .any]
    )))
    + patterns(["npm", "pnpm", "yarn"], ["test"], .none)
    + patterns(["npm run", "pnpm run", "yarn run"], ["test", "build", "lint", "typecheck"], .none)
    + [
        pattern("npx vitest run", .closed(ClosedArguments(operands: .relativePath))),
        pattern("npx vitest", .closed(ClosedArguments(operands: .testPath))),
        pattern("npx jest", .closed(ClosedArguments(operands: .relativePath))),
        pattern("npx tsc", .closed(ClosedArguments(flags: ["--noEmit"], valueFlags: ["-p": .relativePath]))),
        pattern("pytest", .closed(ClosedArguments(flags: ["-q", "-v", "-x"], valueFlags: ["-k": .any], operands: .relativePath))),
    ]
    + patterns(["go"], ["test", "build", "vet"], .closed(ClosedArguments(
        flags: ["-v", "-race", "-short", "-cover"],
        valueFlags: ["-run": .any, "-count": .any, "-timeout": .any], operands: .relativePath
    )))
    + patterns(["cargo"], ["test", "build", "check"], .closed(ClosedArguments(
        flags: ["--release", "--lib", "--bins", "--tests", "--all-targets", "-q", "-v"],
        valueFlags: ["-p": .any, "--package": .any], operands: .nonOption,
        doubleDashOperands: .anyOf([
            .oneOf(["--nocapture", "--exact", "--ignored"]), .numberedOption("--test-threads"), .nonOption,
        ])
    )))
    + [pattern("php artisan test", .none), pattern("composer test", .none), pattern("make test", .none)]

private let defaultEscalate: [CommandPattern] =
    [
        pattern("git push"),
        CommandPattern(name: "git reset --hard", argv: ["git", "reset"], rest: .requiring([.longFlag("--hard")])),
        pattern("git clean"),
        CommandPattern(name: "git branch -D", argv: ["git", "branch"], rest: .requiring([.shortFlag("dD"), .longFlag("--delete")])),
        pattern("git rebase"), pattern("git merge"),
        pattern("gh pr create"), pattern("gh pr merge"), pattern("gh release"), pattern("gh repo delete"),
        CommandPattern(name: "rm -r", argv: ["rm"], rest: .requiring([.shortFlag("rR"), .longFlag("--recursive")])),
        CommandPattern(name: "rm -f", argv: ["rm"], rest: .requiring([.shortFlag("f"), .longFlag("--force")])),
    ]
    + ["sudo", "su", "doas"].map { CommandPattern(name: $0, argv: [$0], matchesAnywhere: true) }
    + ["ssh", "scp", "rsync"].map { pattern($0) }
    + [
        CommandPattern(name: "curl upload", argv: ["curl"], rest: .requiring([
            .optionValue(short: "X", long: "--request", containing: ["post", "put", "delete", "patch"]),
            .shortFlag("dFT"), .prefix("--data"), .prefix("--form"), .prefix("--json"), .prefix("--upload-file"),
        ])),
    ]
    + patterns(["npm", "pnpm", "yarn"], ["publish"])
    + ["vercel", "fly", "flyctl", "kubectl"].map { pattern($0) }
    + patterns(["terraform"], ["apply", "destroy"])
    + [
        CommandPattern(name: "php artisan migrate", argv: ["php", "artisan", "migrate*"]),
        CommandPattern(name: "artisan migrate", argv: ["artisan", "migrate*"]),
        pattern("prisma migrate deploy"),
        CommandPattern(name: "rails db:*", argv: ["rails", "db:*"]),
        CommandPattern(name: "rake db:*", argv: ["rake", "db:*"]),
        pattern("dropdb"),
        CommandPattern(name: "psql -c destructive", argv: ["psql"], rest: .requiring([
            .optionValue(short: "c", long: "--command", containing: ["drop", "delete", "truncate"]),
        ])),
        pattern("mail"), pattern("sendmail"),
    ]
