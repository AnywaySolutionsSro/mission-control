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

/// One pattern per `<prefix> <word>` for each word.
private func patterns(_ prefixes: [String], _ words: [String]) -> [CommandPattern] {
    prefixes.flatMap { prefix in words.map { pattern("\(prefix) \($0)") } }
}

private let noOutputFile = ArgumentRule.forbidding([.longFlag("--output")])

private let defaultAllow: [CommandPattern] =
    ["ls", "cat", "head", "tail", "wc", "grep", "pwd", "echo", "which"].map { pattern($0) }
    + [
        pattern("rg", .forbidding([.prefix("--pre")])),
        pattern("find", .forbidding(
            ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fls", "-fprint", "-fprint0", "-fprintf"].map(ArgumentMatcher.exact)
        )),
        pattern("git status"), pattern("git diff", noOutputFile), pattern("git log", noOutputFile),
        pattern("git show", noOutputFile), pattern("git branch", .none),
        pattern("git branch --list", .forbidding([.prefix("-")])), pattern("git rev-parse"),
    ]
    + patterns(["swift"], ["build", "test"])
    + patterns(["npm", "pnpm", "yarn"], ["test"])
    + patterns(["npm run", "pnpm run", "yarn run"], ["test", "build", "lint", "typecheck"])
    + patterns(["npx"], ["vitest", "jest", "tsc"])
    + [pattern("pytest")]
    + patterns(["go"], ["test", "build", "vet"])
    + patterns(["cargo"], ["test", "build", "check"])
    + [pattern("php artisan test"), pattern("composer test"), pattern("make test")]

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
