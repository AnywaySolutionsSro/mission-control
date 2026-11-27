/// One token of a simple command, after quote removal.
struct ShellWord: Equatable, Sendable {
    let value: String
    /// The shell would expand it at run time: an unquoted or double-quoted `$`, an
    /// unquoted glob or brace character (`* ? [ { }`), or a leading `=` (zsh).
    let isDynamic: Bool
    /// A redirection operator such as `>`, `2>&` or `&>`. The word after it is its target.
    let isRedirection: Bool

    init(value: String, isDynamic: Bool = false, isRedirection: Bool = false) {
        self.value = value
        self.isDynamic = isDynamic
        self.isRedirection = isRedirection
    }

    /// `NAME=value` or `NAME+=value`, judged on the unquoted text (a safe over-approximation).
    var isAssignment: Bool {
        guard let equals = value.firstIndex(of: "=") else { return false }
        var name = value[..<equals]
        if name.hasSuffix("+") { name = name.dropLast() }
        guard let first = name.unicodeScalars.first, !(48...57).contains(first.value) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && $0.properties.isAlphabetic) || (48...57).contains($0.value) }
    }
}

extension StringProtocol {
    /// Every scalar is `0`–`9` (true when empty). Checked per scalar: a `Character`
    /// such as `1` + U+0301 is not a digit to the shell.
    var isASCIIDigits: Bool { unicodeScalars.allSatisfy { (48...57).contains($0.value) } }
}

/// A simple command: the tokens between two control operators.
struct ShellSegment: Equatable, Sendable {
    var tokens: [ShellWord] = []

    /// The tokens without redirection operators. Redirection targets stay, so a
    /// command hidden behind `>/dev/null git push` is still seen.
    var words: [ShellWord] { fileTokens.filter { !$0.isRedirection } }
    /// A redirection to or from a file. Duplicating a descriptor (`2>&1`) is not one.
    var hasRedirection: Bool { fileTokens.contains(where: \.isRedirection) }

    /// The tokens without fd duplications: `[n]>&m`, `[n]<&m` or `[n]>&-` where `m`
    /// is digits. (`>&file` writes a file, so it stays.)
    private var fileTokens: [ShellWord] {
        var result: [ShellWord] = []
        var index = 0
        while index < tokens.count {
            if index + 1 < tokens.count, Self.isDuplication(tokens[index], tokens[index + 1]) {
                index += 2
            } else {
                result.append(tokens[index])
                index += 1
            }
        }
        return result
    }

    private static func isDuplication(_ op: ShellWord, _ target: ShellWord) -> Bool {
        guard op.isRedirection, op.value.hasSuffix(">&") || op.value.hasSuffix("<&"), op.value.dropLast(2).isASCIIDigits,
              !target.isRedirection, !target.isDynamic else { return false }
        return target.value == "-" || (!target.value.isEmpty && target.value.isASCIIDigits)
    }

    /// The tokens without redirection operators and their targets: what the shell
    /// actually runs (`git 2>/dev/null push` is `git push`).
    var commandWords: [ShellWord] {
        var result: [ShellWord] = []
        var skipTarget = false
        for token in fileTokens {
            if token.isRedirection {
                skipTarget = true
            } else if skipTarget {
                skipTarget = false
            } else {
                result.append(token)
            }
        }
        return result
    }
}

/// Splits a shell command line into simple commands.
public enum ShellSplitter {
    /// The words of each simple command, with POSIX quoting removed. Splits on `;`,
    /// `&&`, `||`, `|`, `|&`, `&` and newlines; skips comments; keeps redirection
    /// operators as their own tokens.
    ///
    /// Returns `nil` for anything it cannot model: `$(`, backticks, `<(`, `>(`,
    /// here-docs and here-strings, `eval`, subshells and other parentheses,
    /// unbalanced quotes, a trailing backslash, NUL, or a misplaced operator.
    public static func segments(_ command: String) -> [[String]]? {
        parse(command)?.map { $0.tokens.map(\.value) }
    }

    static func parse(_ command: String) -> [ShellSegment]? {
        var lexer = ShellLexer(command)
        return lexer.run()
    }
}

/// A POSIX-style lexer over Unicode scalars, which map one-to-one onto the ASCII
/// bytes the shell treats specially (a `Character` could fuse `;` with a combining mark).
private struct ShellLexer {
    private static let unmodelable: Set<Unicode.Scalar> = ["\0", "`", "(", ")"]
    private static let globs: Set<Unicode.Scalar> = ["*", "?", "[", "{", "}"]
    private static let redirectionTail: Set<Unicode.Scalar> = ["<", ">", "&", "|", "!"]
    private static let doubleQuoteEscapes: Set<Unicode.Scalar> = ["$", "`", "\"", "\\", "\n"]

    private let scalars: [Unicode.Scalar]
    private var index = 0
    private var segments: [ShellSegment] = []
    private var segment = ShellSegment()
    private var word = WordBuffer()
    /// After `&&`, `||` or `|`, a command must follow.
    private var awaitingCommand = false

    init(_ command: String) {
        scalars = Array(command.unicodeScalars)
    }

    mutating func run() -> [ShellSegment]? {
        while index < scalars.count {
            guard step() else { return nil }
        }
        finishWord()
        if !segment.tokens.isEmpty {
            segments.append(segment)
        } else if awaitingCommand {
            return nil
        }
        let callsEval = segments.contains { $0.words.contains { $0.value == "eval" } }
        return callsEval ? nil : segments
    }

    private func peek(_ offset: Int = 1) -> Unicode.Scalar? {
        index + offset < scalars.count ? scalars[index + offset] : nil
    }

    private mutating func step() -> Bool {
        let scalar = scalars[index]
        switch scalar {
        case _ where Self.unmodelable.contains(scalar):
            return false
        case " ", "\t":
            finishWord()
            index += 1
        case "\n":
            return separate(length: 1, continues: false, isNewline: true)
        case "#" where !word.started:
            while index < scalars.count, scalars[index] != "\n" { index += 1 }
        case "\\":
            return backslash()
        case "'":
            return singleQuoted()
        case "\"":
            return doubleQuoted()
        case "$":
            guard peek() != "(" else { return false }
            word.append("$", dynamic: true)
            index += 1
        case ";":
            return separate(length: 1, continues: false)
        case "&":
            return ampersand()
        case "|":
            return separate(length: peek() == "|" || peek() == "&" ? 2 : 1, continues: true)
        case "<", ">":
            return redirection()
        default:
            word.append(scalar, dynamic: Self.globs.contains(scalar) || (scalar == "=" && !word.started))
            index += 1
        }
        return true
    }

    private mutating func ampersand() -> Bool {
        switch peek() {
        case "&": separate(length: 2, continues: true)
        case ">": redirection()
        default: separate(length: 1, continues: false)
        }
    }

    private mutating func separate(length: Int, continues: Bool, isNewline: Bool = false) -> Bool {
        finishWord()
        index += length
        guard !segment.tokens.isEmpty else { return isNewline }
        segments.append(segment)
        segment = ShellSegment()
        awaitingCommand = continues
        return true
    }

    private mutating func backslash() -> Bool {
        guard let next = peek() else { return false }
        index += 2
        if next != "\n" { word.append(next, quoted: true) }
        return true
    }

    private mutating func singleQuoted() -> Bool {
        guard let end = scalars[(index + 1)...].firstIndex(of: "'") else { return false }
        word.started = true
        word.quoted = true
        for scalar in scalars[(index + 1)..<end] { word.append(scalar) }
        index = end + 1
        return true
    }

    private mutating func doubleQuoted() -> Bool {
        word.started = true
        word.quoted = true
        index += 1
        while index < scalars.count {
            let scalar = scalars[index]
            switch scalar {
            case "\"":
                index += 1
                return true
            case "`":
                return false
            case "$":
                guard peek() != "(" else { return false }
                word.append("$", dynamic: true)
                index += 1
            case "\\":
                if let next = peek(), Self.doubleQuoteEscapes.contains(next) {
                    if next != "\n" { word.append(next) }
                    index += 2
                } else {
                    word.append("\\")
                    index += 1
                }
            default:
                word.append(scalar)
                index += 1
            }
        }
        return false
    }

    /// A redirection operator, with an unquoted all-digit word before it as its fd.
    private mutating func redirection() -> Bool {
        var op = ""
        if word.isFileDescriptor {
            op = word.text
            word = WordBuffer()
        } else {
            finishWord()
        }
        op.unicodeScalars.append(scalars[index])
        index += 1
        while index < scalars.count, Self.redirectionTail.contains(scalars[index]) {
            op.unicodeScalars.append(scalars[index])
            index += 1
        }
        guard !op.contains("<<") else { return false }
        segment.tokens.append(ShellWord(value: op, isRedirection: true))
        awaitingCommand = false
        return true
    }

    private mutating func finishWord() {
        if word.started {
            let text = word.text
            segment.tokens.append(ShellWord(value: text, isDynamic: word.dynamic && text != "["))
            awaitingCommand = false
        }
        word = WordBuffer()
    }
}

private struct WordBuffer {
    var scalars = String.UnicodeScalarView()
    var started = false
    var dynamic = false
    var quoted = false

    var text: String { String(scalars) }

    var isFileDescriptor: Bool {
        started && !quoted && !dynamic && scalars.allSatisfy { (48...57).contains($0.value) }
    }

    mutating func append(_ scalar: Unicode.Scalar, dynamic: Bool = false, quoted: Bool = false) {
        scalars.append(scalar)
        started = true
        self.dynamic = self.dynamic || dynamic
        self.quoted = self.quoted || quoted
    }
}
