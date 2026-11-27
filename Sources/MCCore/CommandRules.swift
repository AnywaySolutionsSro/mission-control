/// A simple command after normalisation: wrappers, assignments and git global
/// options removed, `sh -c` scripts expanded, the executable reduced to its
/// lower-cased basename.
struct NormalizedCommand: Equatable, Sendable {
    /// `words[0]` is the command name. Empty for a segment of only assignments.
    let words: [ShellWord]
    /// False when anything could change what the command does beyond its words:
    /// a redirection, an assignment, an expansion, a path to the executable, or
    /// an option of a wrapper or of git that is not known to be harmless.
    let isAllowable: Bool
    /// It came from a `sh -c` script, so its words were not seen in the outer command.
    let isFromScript: Bool
    /// Shell nesting level.
    let depth: Int

    var argv: [String] { words.map(\.value) }

    func fromScript() -> NormalizedCommand {
        NormalizedCommand(words: words, isAllowable: isAllowable, isFromScript: true, depth: depth)
    }
}

enum CommandNormalizer {
    static let maxDepth = 4
    static let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh"]
    private static let reserved: Set<String> = [
        "!", "{", "}", "[[", "]]", "if", "then", "else", "elif", "fi", "case", "esac", "for", "select",
        "while", "until", "do", "done", "in", "function", "coproc", "repeat", "foreach", "end", "always",
    ]

    private static let wrappers: [String: OptionSpec] = [
        "env": OptionSpec(
            shortNoArg: ["i", "0", "v"], shortWithArg: ["u", "C", "P", "L", "U"], shortUnmodelable: ["S"],
            longNoArg: ["ignore-environment", "null", "debug"], longWithArg: ["unset", "chdir"],
            longUnmodelable: ["split-string"], acceptsAssignments: true
        ),
        "command": OptionSpec(shortNoArg: ["p", "v", "V"], safe: ["p"]),
        "builtin": OptionSpec(),
        "exec": OptionSpec(shortNoArg: ["c", "l"], shortWithArg: ["a"]),
        "nohup": OptionSpec(),
        "noglob": OptionSpec(),
        "nocorrect": OptionSpec(),
        "-": OptionSpec(),
        "time": OptionSpec(
            shortNoArg: ["a", "h", "l", "p", "q", "v"], shortWithArg: ["f", "o"],
            longNoArg: ["append", "portability", "quiet", "verbose"], longWithArg: ["format", "output"], safe: ["p"]
        ),
        "nice": OptionSpec(shortWithArg: ["n"], longWithArg: ["adjustment"], safe: ["n", "adjustment"]),
    ]

    private static let git = OptionSpec(
        shortNoArg: ["p", "P", "v", "h"], shortWithArg: ["C", "c"],
        longNoArg: [
            "no-pager", "paginate", "bare", "no-replace-objects", "literal-pathspecs", "glob-pathspecs",
            "noglob-pathspecs", "icase-pathspecs", "no-optional-locks", "no-lazy-fetch", "no-advice",
            "exec-path", "html-path", "man-path", "info-path", "version", "help", "list-cmds",
        ],
        longWithArg: ["git-dir", "work-tree", "namespace", "config-env", "super-prefix"],
        safe: ["C", "no-pager"]
    )

    private static let shell = OptionSpec(
        shortNoArg: nil, shortWithArg: ["o", "O"], longWithArg: ["rcfile", "init-file"], safe: nil, acceptsPlus: true
    )

    /// The lower-cased last path component.
    static func commandName(_ word: String) -> String {
        let name = word.lastIndex(of: "/").map { word[word.index(after: $0)...] } ?? Substring(word)
        return name.lowercased()
    }

    /// Normalises one simple command. `nil` means it cannot be modelled.
    static func normalize(_ words: ArraySlice<ShellWord>, allowable: Bool, depth: Int) -> [NormalizedCommand]? {
        var rest = words
        var allowable = allowable
        while let first = rest.first, first.isAssignment {
            rest = rest.dropFirst()
            allowable = false
        }
        while let first = rest.first {
            guard !first.isDynamic, !reserved.contains(first.value) else { return nil }
            let name = commandName(first.value)
            guard let spec = wrappers[name] else {
                return command(name: name, rest, allowable: allowable, depth: depth)
            }
            guard let parsed = OptionParser.parse(rest.dropFirst(), spec) else { return nil }
            rest = parsed.rest
            allowable = allowable && parsed.isAllowable
        }
        return [NormalizedCommand(words: [], isAllowable: false, isFromScript: false, depth: depth)]
    }

    /// `words[0]` is the executable, `name` its normalised name.
    private static func command(
        name: String, _ words: ArraySlice<ShellWord>, allowable: Bool, depth: Int
    ) -> [NormalizedCommand]? {
        var args = words.dropFirst()
        var allowable = allowable && !words[words.startIndex].value.contains("/")
        if shells.contains(name) {
            guard let parsed = OptionParser.parse(args, shell) else { return nil }
            if parsed.seen.contains("c") {
                return script(parsed.rest.first, allowable: allowable && parsed.isAllowable, depth: depth)
            }
            // Without -c and without a script file the shell runs commands from stdin.
            guard !parsed.rest.isEmpty else { return nil }
        }
        if name == "git" {
            guard let parsed = OptionParser.parse(args, git) else { return nil }
            args = parsed.rest
            allowable = allowable && parsed.isAllowable
        }
        allowable = allowable && !args.contains(where: \.isDynamic)
        let normalized = [ShellWord(value: name)] + args
        return [NormalizedCommand(words: normalized, isAllowable: allowable, isFromScript: false, depth: depth)]
    }

    /// The commands of a `sh -c` script.
    private static func script(_ word: ShellWord?, allowable: Bool, depth: Int) -> [NormalizedCommand]? {
        guard depth < maxDepth, let word, !word.isDynamic, let segments = ShellSplitter.parse(word.value) else {
            return nil
        }
        var commands: [NormalizedCommand] = []
        for segment in segments {
            guard let inner = normalize(segment, allowable: allowable, depth: depth + 1) else { return nil }
            commands += inner.map { $0.fromScript() }
        }
        return commands
    }

    /// Normalises every reading of a segment. With a redirection both readings are
    /// kept: the targets may hide the command (`>/dev/null git push`) or split it
    /// (`git 2>/dev/null push`). A redirected segment is never allowable.
    static func normalize(_ segment: ShellSegment, allowable: Bool, depth: Int) -> [NormalizedCommand]? {
        let readings = segment.hasRedirection ? [segment.words, segment.commandWords] : [segment.words]
        var commands: [NormalizedCommand] = []
        for words in readings {
            let allowable = allowable && !segment.hasRedirection
            guard let normalized = normalize(ArraySlice(words), allowable: allowable, depth: depth) else { return nil }
            commands += normalized
        }
        return commands
    }
}

/// The options a command accepts before its operands.
struct OptionSpec: Sendable {
    /// Single-letter options without a value. `nil` accepts every letter.
    var shortNoArg: Set<Character>? = []
    var shortWithArg: Set<Character> = []
    /// Options whose effect cannot be modelled (such as `env -S`).
    var shortUnmodelable: Set<Character> = []
    var longNoArg: [String] = []
    var longWithArg: [String] = []
    var longUnmodelable: [String] = []
    /// Options (letters or long names, exactly) that keep the command allowable. `nil`: all.
    var safe: Set<String>? = []
    /// Also parse `+o`-style options.
    var acceptsPlus = false
    /// `NAME=value` operands before the command (`env`).
    var acceptsAssignments = false
}

struct ParsedOptions {
    var rest: ArraySlice<ShellWord>
    var seen: Set<String> = []
    var isAllowable = true
}

enum OptionParser {
    /// Consumes leading options of `words`; `nil` when they cannot be modelled.
    static func parse(_ words: ArraySlice<ShellWord>, _ spec: OptionSpec) -> ParsedOptions? {
        var parsed = ParsedOptions(rest: words)
        while let word = parsed.rest.first {
            let value = word.value
            if value == "--" {
                parsed.rest = parsed.rest.dropFirst()
                break
            }
            guard value.count > 1, value.hasPrefix("-") || (spec.acceptsPlus && value.hasPrefix("+")) else { break }
            guard !word.isDynamic else { return nil }
            parsed.rest = parsed.rest.dropFirst()
            let modelled = value.hasPrefix("--")
                ? parseLong(value.dropFirst(2), spec, &parsed)
                : parseCluster(Array(value.dropFirst()), spec, &parsed)
            guard modelled else { return nil }
        }
        while spec.acceptsAssignments, let word = parsed.rest.first, word.isAssignment {
            parsed.rest = parsed.rest.dropFirst()
            parsed.isAllowable = false
        }
        return parsed
    }

    /// GNU-style: an unambiguous prefix of a long option is accepted.
    private static func parseLong(_ body: Substring, _ spec: OptionSpec, _ parsed: inout ParsedOptions) -> Bool {
        let name = String(body.prefix { $0 != "=" })
        let hasValue = body.contains("=")
        func known(_ names: [String]) -> Bool { names.contains { $0.hasPrefix(name) } }
        guard !known(spec.longUnmodelable) else { return false }
        parsed.seen.insert(name)
        let isKnown = known(spec.longNoArg) || known(spec.longWithArg)
        if !isKnown || !(spec.safe?.contains(name) ?? true) {
            parsed.isAllowable = false
        }
        guard known(spec.longWithArg), !hasValue else { return true }
        return consumeValue(&parsed)
    }

    private static func parseCluster(_ letters: [Character], _ spec: OptionSpec, _ parsed: inout ParsedOptions) -> Bool {
        for (offset, letter) in letters.enumerated() {
            guard !spec.shortUnmodelable.contains(letter) else { return false }
            parsed.seen.insert(String(letter))
            let takesValue = spec.shortWithArg.contains(letter)
            let isKnown = takesValue || (spec.shortNoArg?.contains(letter) ?? true)
            if !isKnown || !(spec.safe?.contains(String(letter)) ?? true) {
                parsed.isAllowable = false
            }
            if takesValue {
                return offset < letters.count - 1 || consumeValue(&parsed)
            }
        }
        return true
    }

    private static func consumeValue(_ parsed: inout ParsedOptions) -> Bool {
        guard !parsed.rest.isEmpty else { return false }
        parsed.rest = parsed.rest.dropFirst()
        return true
    }
}

extension CommandPattern {
    /// Allow matching: `argv` is an exact prefix of `command` (whose first token is
    /// already the normalised command name) and the rest satisfies `rest`.
    func allows(_ command: [String]) -> Bool {
        guard !argv.isEmpty, command.count >= argv.count,
              zip(argv, command).allSatisfy({ Self.token($0, matches: $1) }) else { return false }
        return rest.isSatisfied(by: Array(command.dropFirst(argv.count)))
    }

    /// Whether `name`, a lower-cased command name, matches the pattern's first token.
    func matchesHead(_ name: String) -> Bool {
        argv.first.map { Self.token($0.lowercased(), matches: name) } ?? false
    }

    /// Escalate matching: case-insensitive, skipping option tokens between pattern tokens.
    /// Tokens are lower-cased only as they are reached, keeping a miss cheap.
    func escalates(_ command: [String]) -> Bool {
        guard let first = command.first, matchesHead(first.lowercased()) else { return false }
        var cursor = 1
        for expected in argv.dropFirst().map({ $0.lowercased() }) {
            while cursor < command.count, command[cursor].hasPrefix("-"),
                  !Self.token(expected, matches: command[cursor].lowercased()) {
                cursor += 1
            }
            guard cursor < command.count, Self.token(expected, matches: command[cursor].lowercased()) else {
                return false
            }
            cursor += 1
        }
        return rest.isSatisfied(by: Array(command[cursor...]))
    }

    private static func token(_ expected: String, matches actual: String) -> Bool {
        if expected == "*" { return true }
        if expected.hasSuffix("*") { return actual.hasPrefix(expected.dropLast()) }
        return expected == actual
    }
}

extension ArgumentRule {
    func isSatisfied(by args: [String]) -> Bool {
        let matches = { (matchers: [ArgumentMatcher]) in
            args.indices.contains { index in matchers.contains { $0.matches(args, at: index) } }
        }
        switch self {
        case .any: return true
        case .none: return args.isEmpty
        case .forbidding(let matchers): return !matches(matchers)
        case .requiring(let matchers): return matches(matchers)
        }
    }
}

extension ArgumentMatcher {
    func matches(_ args: [String], at index: Int) -> Bool {
        let arg = args[index]
        let next = index + 1 < args.count ? args[index + 1] : nil
        switch self {
        case .exact(let expected):
            return arg == expected
        case .prefix(let expected):
            return arg.hasPrefix(expected)
        case .shortFlag(let letters):
            return Self.cluster(arg).contains(where: letters.contains)
        case .longFlag(let long):
            return Self.isLong(arg, long)
        case .optionValue(let short, let long, let needles):
            guard let value = Self.value(of: arg, next: next, short: short, long: long) else { return false }
            let lowered = value.lowercased()
            return needles.contains { lowered.contains($0) }
        }
    }

    /// The letters of a single-dash option cluster, or "" for anything else.
    private static func cluster(_ arg: String) -> Substring {
        arg.hasPrefix("-") && !arg.hasPrefix("--") ? arg.dropFirst() : ""
    }

    private static func isLong(_ arg: String, _ long: String) -> Bool {
        let name = arg.prefix { $0 != "=" }
        return arg.hasPrefix("--") && name.count >= 3 && long.hasPrefix(name)
    }

    private static func value(of arg: String, next: String?, short: Character, long: String) -> String? {
        if isLong(arg, long) {
            guard let equals = arg.firstIndex(of: "=") else { return next }
            return String(arg[arg.index(after: equals)...])
        }
        let letters = cluster(arg)
        guard let position = letters.firstIndex(of: short) else { return nil }
        let attached = letters[letters.index(after: position)...]
        return attached.isEmpty ? next : String(attached)
    }
}
