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
    /// Non-empty, not starting with `/`, `~` or `-`, and with no `..` component.
    case relativePath
    /// A `relativePath` holding `/` or `.`, so it cannot be a subcommand name.
    case testPath
}

/// The arguments a tool may take when it is allowed without asking.
///
/// An option with a value (`valueFlags`) takes the next token or `=value`. After a
/// bare `--`, only `doubleDashOperands` may follow (nothing when it is `nil`).
public struct ClosedArguments: Sendable, Equatable {
    public var flags: Set<String>
    public var valueFlags: [String: ValueCheck]
    public var operands: ValueCheck?
    public var doubleDashOperands: ValueCheck?
    /// Flags that must be present.
    public var required: [String]

    public init(
        flags: Set<String> = [], valueFlags: [String: ValueCheck] = [:], operands: ValueCheck? = nil,
        doubleDashOperands: ValueCheck? = nil, required: [String] = []
    ) {
        self.flags = flags
        self.valueFlags = valueFlags
        self.operands = operands
        self.doubleDashOperands = doubleDashOperands
        self.required = required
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
        valueFlags: ["-n": .any], operands: .nonOption, required: required
    ))
}

private let defaultAllow: [CommandPattern] =
    ["ls", "cat", "head", "tail", "wc", "grep", "pwd", "echo", "which"].map { pattern($0) }
    + [
        pattern("rg", .forbidding([.prefix("--pre")])),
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
        pattern("npx vitest run", .closed(ClosedArguments(operands: .testPath))),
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
        valueFlags: ["-p": .any, "--package": .any], doubleDashOperands: .nonOption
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
