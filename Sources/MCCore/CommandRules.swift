import Foundation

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

/// Why a command cannot be classified; it escalates with `reason`.
struct Refusal: Error, Equatable {
    let reason: String

    static let unparseable = Refusal(reason: "unparseable shell")
    static let nonASCIICommand = Refusal(reason: "non-ASCII command name")
    static let unknownGitOption = Refusal(reason: "unknown git option")
    static let shellReadsStdin = Refusal(reason: "shell reads stdin")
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

    /// Every git global option makes the command non-allowable: `-C` and `--git-dir`
    /// point git at another repository's config, and `-c` sets config directly.
    private static let git = OptionSpec(
        shortNoArg: ["p", "P", "v", "h"], shortWithArg: ["C", "c"],
        longNoArg: [
            "no-pager", "paginate", "bare", "no-replace-objects", "literal-pathspecs", "glob-pathspecs",
            "noglob-pathspecs", "icase-pathspecs", "no-optional-locks", "no-lazy-fetch", "no-advice",
            "exec-path", "html-path", "man-path", "info-path", "version", "help", "list-cmds",
        ],
        longWithArg: ["git-dir", "work-tree", "namespace", "config-env", "super-prefix", "attr-source"],
        unknownLong: .unknownGitOption
    )

    private static let shell = OptionSpec(
        shortNoArg: nil, shortWithArg: ["o", "O"], longWithArg: ["rcfile", "init-file", "emulate"], safe: nil,
        acceptsPlus: true
    )

    /// The last path component, folded as a case-insensitive file system compares
    /// names (NFKC and Unicode case folding: `ſudo` and fullwidth `ｓｓｈ` fold to ASCII).
    static func commandName(_ word: String) -> String {
        let name = word.lastIndex(of: "/").map { word[word.index(after: $0)...] } ?? Substring(word)
        return fold(String(name))
    }

    static func fold(_ name: String) -> String {
        name.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
    }

    /// Normalises every reading of a segment. With a redirection both readings are
    /// kept: the targets may hide the command (`>/dev/null git push`) or split it
    /// (`git 2>/dev/null push`). A redirected segment is never allowable.
    static func normalize(_ segment: ShellSegment, allowable: Bool, depth: Int) throws(Refusal) -> [NormalizedCommand] {
        let readings = segment.hasRedirection ? [segment.words, segment.commandWords] : [segment.words]
        var commands: [NormalizedCommand] = []
        for words in readings {
            commands += try normalize(ArraySlice(words), allowable: allowable && !segment.hasRedirection, depth: depth)
        }
        return commands
    }

    /// Normalises one simple command.
    static func normalize(_ words: ArraySlice<ShellWord>, allowable: Bool, depth: Int) throws(Refusal) -> [NormalizedCommand] {
        var rest = words
        var allowable = allowable
        while let first = rest.first, first.isAssignment {
            rest = rest.dropFirst()
            allowable = false
        }
        while let first = rest.first {
            guard !first.isDynamic, !reserved.contains(first.value) else { throw .unparseable }
            // Case-insensitive lookup folds some non-ASCII letters to ASCII (U+017F → "s").
            guard first.value.unicodeScalars.allSatisfy(\.isASCII) else { throw .nonASCIICommand }
            let name = commandName(first.value)
            guard let spec = wrappers[name] else {
                return try command(name: name, rest, allowable: allowable, depth: depth)
            }
            let parsed = try OptionParser.parse(rest.dropFirst(), spec)
            rest = parsed.rest
            allowable = allowable && parsed.isAllowable
        }
        return [NormalizedCommand(words: [], isAllowable: false, isFromScript: false, depth: depth)]
    }

    /// `words[0]` is the executable, `name` its normalised name.
    private static func command(
        name: String, _ words: ArraySlice<ShellWord>, allowable: Bool, depth: Int
    ) throws(Refusal) -> [NormalizedCommand] {
        var args = words.dropFirst()
        var allowable = allowable && !words[words.startIndex].value.contains("/")
        if shells.contains(name) {
            let parsed = try OptionParser.parse(args, shell)
            if parsed.seen.contains("c") {
                return try script(parsed.rest.first, allowable: allowable && parsed.isAllowable, depth: depth)
            }
            guard !parsed.seen.contains("s"), let operand = parsed.rest.first, !readsStdin(operand.value) else {
                throw .shellReadsStdin
            }
        }
        if name == "git" {
            let parsed = try OptionParser.parse(args, git)
            args = parsed.rest
            allowable = allowable && parsed.isAllowable
        }
        allowable = allowable && !args.contains(where: \.isDynamic)
        let normalized = [ShellWord(value: name)] + args
        return [NormalizedCommand(words: normalized, isAllowable: allowable, isFromScript: false, depth: depth)]
    }

    /// A script operand that is standard input (`-`, `/dev/stdin`, `/dev/fd/0`, …).
    /// The path is standardised first (`//dev/stdin`, `/./dev`, `/tmp/../dev`), and a
    /// relative path whose `..` climbs out of the working directory into a `dev`
    /// directory counts too, since the working directory may sit anywhere.
    private static func readsStdin(_ operand: String) -> Bool {
        guard operand != "-" else { return true }
        var stack: [Substring] = []
        var climbsOut = false
        for component in operand.lowercased().split(separator: "/") where component != "." {
            if component != ".." {
                stack.append(component)
            } else if stack.popLast() == nil {
                climbsOut = true
            }
        }
        return (operand.hasPrefix("/") || climbsOut) && stack.first == "dev"
    }

    /// The commands of a `sh -c` script.
    private static func script(_ word: ShellWord?, allowable: Bool, depth: Int) throws(Refusal) -> [NormalizedCommand] {
        guard depth < maxDepth, let word, !word.isDynamic, let segments = ShellSplitter.parse(word.value) else {
            throw .unparseable
        }
        var commands: [NormalizedCommand] = []
        for segment in segments {
            commands += try normalize(segment, allowable: allowable, depth: depth + 1).map { $0.fromScript() }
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
    /// Refuse an unknown long option instead of treating it as a flag without value.
    var unknownLong: Refusal?
}

struct ParsedOptions {
    var rest: ArraySlice<ShellWord>
    var seen: Set<String> = []
    var isAllowable = true
}

enum OptionParser {
    /// Consumes leading options of `words`.
    static func parse(_ words: ArraySlice<ShellWord>, _ spec: OptionSpec) throws(Refusal) -> ParsedOptions {
        var parsed = ParsedOptions(rest: words)
        while let word = parsed.rest.first {
            let value = word.value
            if value == "--" {
                parsed.rest = parsed.rest.dropFirst()
                break
            }
            guard value.count > 1, value.hasPrefix("-") || (spec.acceptsPlus && value.hasPrefix("+")) else { break }
            guard !word.isDynamic else { throw .unparseable }
            parsed.rest = parsed.rest.dropFirst()
            if value.hasPrefix("--") {
                try parseLong(value.dropFirst(2), spec, &parsed)
            } else {
                try parseCluster(Array(value.dropFirst()), spec, &parsed)
            }
        }
        while spec.acceptsAssignments, let word = parsed.rest.first, word.isAssignment {
            parsed.rest = parsed.rest.dropFirst()
            parsed.isAllowable = false
        }
        return parsed
    }

    /// GNU-style: an unambiguous prefix of a long option is accepted.
    private static func parseLong(_ body: Substring, _ spec: OptionSpec, _ parsed: inout ParsedOptions) throws(Refusal) {
        let name = String(body.prefix { $0 != "=" })
        let hasValue = body.contains("=")
        func known(_ names: [String]) -> Bool { names.contains { $0.hasPrefix(name) } }
        guard !known(spec.longUnmodelable) else { throw .unparseable }
        parsed.seen.insert(name)
        let isKnown = known(spec.longNoArg) || known(spec.longWithArg)
        if !isKnown, let refusal = spec.unknownLong { throw refusal }
        if !isKnown || !(spec.safe?.contains(name) ?? true) {
            parsed.isAllowable = false
        }
        guard known(spec.longWithArg), !hasValue else { return }
        try consumeValue(&parsed)
    }

    private static func parseCluster(_ letters: [Character], _ spec: OptionSpec, _ parsed: inout ParsedOptions) throws(Refusal) {
        for (offset, letter) in letters.enumerated() {
            guard !spec.shortUnmodelable.contains(letter) else { throw .unparseable }
            parsed.seen.insert(String(letter))
            let takesValue = spec.shortWithArg.contains(letter)
            let isKnown = takesValue || (spec.shortNoArg?.contains(letter) ?? true)
            if !isKnown || !(spec.safe?.contains(String(letter)) ?? true) {
                parsed.isAllowable = false
            }
            if takesValue {
                if offset == letters.count - 1 { try consumeValue(&parsed) }
                return
            }
        }
    }

    private static func consumeValue(_ parsed: inout ParsedOptions) throws(Refusal) {
        guard !parsed.rest.isEmpty else { throw .unparseable }
        parsed.rest = parsed.rest.dropFirst()
    }
}

extension CommandPattern {
    /// Options known to take a separate value, per command, for escalate matching.
    private static let valueOptions: [String: Set<String>] = {
        let packageManager: Set<String> = ["--registry", "--otp", "--tag", "--access", "-w", "--workspace"]
        return ["gh": ["-r", "--repo"], "npm": packageManager, "pnpm": packageManager, "yarn": packageManager]
    }()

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

    /// Escalate matching: case-insensitive. Between pattern tokens it skips options
    /// and their values: always for a listed value option, otherwise one following
    /// non-option token that is not the expected one (over-matching is safe here).
    func escalates(_ command: [String]) -> Bool {
        guard let first = command.first, matchesHead(first.lowercased()) else { return false }
        let listed = Self.valueOptions[first.lowercased()] ?? []
        let lowered = { (index: Int) in command[index].lowercased() }
        var cursor = 1
        for expected in argv.dropFirst().map({ $0.lowercased() }) {
            while cursor < command.count, !Self.token(expected, matches: lowered(cursor)) {
                let option = lowered(cursor)
                guard option.hasPrefix("-") else { return false }
                cursor += 1
                guard cursor < command.count, !command[cursor].hasPrefix("-") else { continue }
                let isValue = listed.contains(option) || !Self.token(expected, matches: lowered(cursor))
                if isValue { cursor += 1 }
            }
            guard cursor < command.count else { return false }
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
        case .closed(let closed): return closed.accepts(args)
        }
    }
}

extension ClosedArguments {
    func accepts(_ args: [String]) -> Bool {
        var seen: Set<String> = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            index += 1
            if arg == "--" {
                guard let check = doubleDashOperands, args[index...].allSatisfy(check.accepts) else { return false }
                break
            }
            if flags.contains(arg) || isNumericFlag(arg) {
                seen.insert(arg)
                continue
            }
            let name = String(arg.prefix { $0 != "=" })
            if let check = valueFlags[name] {
                let inline = name.count < arg.count
                guard inline || index < args.count else { return false }
                let value = inline ? String(arg.dropFirst(name.count + 1)) : args[index]
                index += inline ? 0 : 1
                // A value that looks like an option could be parsed as one (cargo -p --config=…).
                guard !value.hasPrefix("-"), check.accepts(value) else { return false }
                continue
            }
            if let letters = clusterFlags(arg) {
                seen.formUnion(letters)
                continue
            }
            guard !arg.hasPrefix("-"), let operands, operands.accepts(arg) else { return false }
        }
        return required.allSatisfy(seen.contains)
    }

    private func isNumericFlag(_ arg: String) -> Bool {
        allowsNumericFlag && arg.count > 1 && arg.hasPrefix("-") && arg.dropFirst().isASCIIDigits
    }

    /// `-qx` as `-q` and `-x`, when every letter is a flag without a value; the last letter
    /// may instead be an `attachedCountFlags` option followed by ASCII digits (`-rnA1`).
    private func clusterFlags(_ arg: String) -> [String]? {
        guard arg.count > 2, arg.hasPrefix("-"), !arg.hasPrefix("--") else { return nil }
        var body = arg.dropFirst()
        let digits = body.reversed().prefix { $0.isASCII && $0.isNumber }.count
        if digits > 0 {
            body = body.dropLast(digits)
            guard let last = body.last, attachedCountFlags.contains("-\(last)") else { return nil }
            body = body.dropLast()
        }
        let letters = body.map { "-\($0)" }
        return letters.allSatisfy(flags.contains) ? letters : nil
    }
}

extension ValueCheck {
    func accepts(_ value: String) -> Bool {
        switch self {
        case .any: return true
        case .oneOf(let values): return values.contains(value)
        case .nonOption: return !value.hasPrefix("-")
        case .relativePath: return Self.isRelativePath(value)
        case .testPath: return Self.isRelativePath(value) && (value.contains("/") || value.contains("."))
        case .numberedOption(let option):
            let number = value.dropFirst(option.count + 1)
            return value.hasPrefix(option + "=") && !number.isEmpty && number.isASCIIDigits
        case .anyOf(let checks): return checks.contains { $0.accepts(value) }
        }
    }

    /// `@` is excluded too: pytest and others read arguments from `@file`.
    private static func isRelativePath(_ value: String) -> Bool {
        guard let first = value.first, !"/~-@".contains(first) else { return false }
        return !value.split(separator: "/").contains("..")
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
