import Foundation
import MCProtocol

/// The redaction every byte the doctor reads passes (spec §15.2). Two independent filters:
///
/// 1. A structured file is shown as an outline (`ConfigRedactor+Outline.swift`). A value is
///    shown only when its key path is on the target's allowlist; every other value is a
///    placeholder that says its kind and size.
/// 2. On top of that, anything shaped like a secret is redacted wherever it is
///    (`redactLine`): what follows a name, a flag or a marker that looks secret, up to the
///    end of the command; a URL's user part; a webhook's path; tokens by their prefix,
///    JWTs, and 32 or more characters of base64 or hex.
///
/// The second filter guesses by shape. It can hide harmless text (a UUID, a long file name
/// with digits) and it cannot know a secret under an ordinary name with no known shape.
/// Whatever is shown as free text depends on it: hook and MCP commands on the allowlist,
/// hook scripts, and the project's files in a doctor run. A config file's other values do
/// not: no allowlist holds an environment, a header or an argument, permission rules show
/// their first word only, and agent config read as a file keeps keys only (`keysOnly`).
enum ConfigRedactor {
    static let redacted = "‹redacted›"
    /// A longer line is cut before it is scanned.
    static let maxLineBytes = 4 << 10
    static let maxOutlineLines = 2000
    /// Containers nested deeper than this are not opened.
    static let maxDepth = 32
    static let maxShownBytes = 600
    static let maxKeyBytes = 120
    static let maxNameLength = 128
    static let maxWordLength = 64
    /// A run of token characters this long may be a secret.
    static let minTokenLength = 32

    /// Text that marks a name as secret wherever it stands in the name (matched folded).
    static let secretWords = [
        "secret", "pass", "pwd", "token", "credential", "auth", "bearer", "cookie", "signature",
        "apikey", "api_key", "api-key", "private_key", "private-key", "access_key", "access-key",
    ]
    /// Short words that mark a name as secret only as a whole part of it (`GH_PAT`, `user.pin`).
    static let secretParts: Set<String> = ["pat", "pin", "sig", "key", "pw"]
    /// Flags whose value is a credential although their name does not say so.
    static let credentialFlags: Set<String> = ["-u", "--user"]
    /// Programs whose `-p` and `-a` take a password, attached (`-pVALUE`) or as the next word.
    static let passwordTools = ["mysql", "mysqldump", "mysqladmin", "sshpass", "redis-cli", "mongo", "mongosh"]

    // MARK: - Names and values

    /// Whether a key, variable or flag name says that its value is a secret. Case, width
    /// and diacritics are folded. It holds one of `secretWords`, ends in "key", or one of
    /// its parts (split at anything that is not a letter or a digit) is in `secretParts`.
    static func isSecretName(_ name: String) -> Bool {
        let folded = name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
        if folded.hasSuffix("key") || secretWords.contains(where: folded.contains) { return true }
        return folded.split { !($0.isLetter || $0.isNumber) }.contains { secretParts.contains(String($0)) }
    }

    /// Whether a value must not be shown as it is even on an allowlisted path.
    static func isSecretLooking(key: String, value: String) -> Bool {
        isSecretName(key) || redact(value) != value
    }

    /// Text of several lines, redacted with what one line says about the next
    /// (`redact(lines:with:)`). Lines are joined with "\n".
    static func redact(_ text: String) -> String {
        redact(lines: text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)).joined(separator: "\n")
    }

    /// Lines in order, each through `line`, with two rules that span lines:
    /// - from a line that holds `-----BEGIN` to one that holds `-----END` (or to the end,
    ///   when none does) every line is `‹redacted›`;
    /// - a line that ends in a backslash and had something redacted continues on the next
    ///   line, which is `‹redacted›` whole, and so on while lines end in a backslash.
    static func redact(lines: [String], with line: (String) -> String = redactLine) -> [String] {
        var isKey = false
        var isContinued = false
        return lines.map { raw in
            if isKey || raw.contains("-----BEGIN") {
                isKey = !raw.contains("-----END")
                isContinued = false
                return redacted
            }
            let shown = isContinued ? redacted : line(raw)
            isContinued = raw.hasSuffix("\\") && shown != raw
            return shown
        }
    }

    /// One line of a script, a command or a file with everything shaped like a secret
    /// replaced by `‹redacted›`. At most `maxLineBytes` of the line are kept.
    static func redactLine(_ line: String) -> String {
        let cut = SupervisorText.bounded(line, maxBytes: maxLineBytes)
        if cut.contains("-----BEGIN") { return redacted }
        return SupervisorText.bounded(hideTokens(redactNamed(cut)), maxBytes: maxLineBytes)
    }

    /// One line of a config file with its keys and structure and nothing else. A string
    /// followed by a colon is a key and is kept. Every other string is `"‹redacted›"`
    /// (cut at its opening quote when the line does not close it). Outside strings only
    /// `{ } [ ] , :` and spaces are kept: any other run (a number, a word, a comment, a
    /// single-quoted string) is `‹redacted›`. Keys then pass `hideTokens`.
    static func keysOnly(_ line: String) -> String {
        let characters = Array(SupervisorText.bounded(line, maxBytes: maxLineBytes))
        var output = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\"" {
                let end = stringEnd(from: index, in: characters)
                let isClosed = end <= characters.count
                var after = end
                while after < characters.count, characters[after] == " " || characters[after] == "\t" { after += 1 }
                if isClosed, after < characters.count, characters[after] == ":" {
                    output += String(characters[index..<end])
                } else {
                    output += "\"" + redacted + (isClosed ? "\"" : "")
                }
                index = isClosed ? end : characters.count
            } else if isStructure(character) {
                output.append(character)
                index += 1
            } else {
                while index < characters.count, characters[index] != "\"", !isStructure(characters[index]) { index += 1 }
                output += redacted
            }
        }
        return SupervisorText.bounded(hideTokens(output), maxBytes: maxLineBytes)
    }

    private static func isStructure(_ character: Character) -> Bool {
        character.isWhitespace || "{}[],:".contains(character)
    }

    // MARK: - Names, flags and what follows them

    private static let passwordTool = expression(#"(?<![\w-])(?:"# + passwordTools.joined(separator: "|") + #")(?![\w-])"#)

    /// Everything that follows a secret name, flag or call argument, up to the end of its
    /// command (`segmentEnd`). Nothing after the name survives in part: a value of several
    /// words, a second quoted piece and a `$(…)` all go with it.
    private static func redactNamed(_ line: String) -> String {
        let characters = Array(line)
        let hasPasswordTool = passwordTool.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
        var output = ""
        var copied = 0
        var index = 0
        while index < characters.count {
            guard let start = valueStart(at: index, in: characters, passwordFlags: hasPasswordTool) else {
                index += 1
                continue
            }
            let end = segmentEnd(from: start, in: characters)
            let value = String(characters[start..<end]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
            guard !value.isEmpty, value != redacted else {
                index += 1
                continue
            }
            output += String(characters[copied..<start]) + redacted
            copied = end
            index = end
        }
        return output + String(characters[copied...])
    }

    /// Where a secret value starts, when what stands at `index` introduces one:
    /// - `=` or `:` after a secret name: `NAME=…`, `name: …`, `"name": …`, `x["name"] = …`,
    ///   `os.environ['NAME'] = …`, `--flag=…` (a credential flag too);
    /// - `,` after a quoted secret name: `setenv("NAME", …)`;
    /// - a flag at the start of a word, followed by a space: `--token …`, `-u …`, and after
    ///   a password tool `-p …` or `-a …`, or their attached form `-p…`.
    private static func valueStart(at index: Int, in characters: [Character], passwordFlags: Bool) -> Int? {
        let character = characters[index]
        if character == "=" || character == ":" {
            let name = name(before: index, in: characters)
            guard isSecretName(name) || credentialFlags.contains(name) else { return nil }
            return skip("=> \t", from: index + 1, in: characters)
        }
        if character == "," {
            let before = skipBack(" \t", from: index, in: characters)
            guard before > 0, characters[before - 1] == "\"" || characters[before - 1] == "'" else { return nil }
            return isSecretName(name(before: index, in: characters)) ? skip(" \t", from: index + 1, in: characters) : nil
        }
        guard character == "-", index == 0 || characters[index - 1].isWhitespace else { return nil }
        var end = index
        while end < characters.count, end - index < maxNameLength, isNameCharacter(characters[end]) { end += 1 }
        let flag = String(characters[index..<end])
        let isPasswordFlag = passwordFlags && (flag.hasPrefix("-p") || flag.hasPrefix("-a"))
        guard isSecretName(flag) || credentialFlags.contains(flag) || isPasswordFlag else { return nil }
        // `-pVALUE`: the value is attached, whatever it reads as.
        if isPasswordFlag, flag.count > 2 { return index + 2 }
        let start = skip(" \t", from: end, in: characters)
        return start > end && start < characters.count && characters[start] != "-" ? start : nil
    }

    private static func skip(_ set: String, from start: Int, in characters: [Character]) -> Int {
        var index = start
        while index < characters.count, set.contains(characters[index]) { index += 1 }
        return index
    }

    private static func skipBack(_ set: String, from end: Int, in characters: [Character]) -> Int {
        var index = end
        while index > 0, set.contains(characters[index - 1]) { index -= 1 }
        return index
    }

    /// The name that ends just before `index`: letters, digits, `_`, `.` and `-`. Spaces,
    /// and up to three closing quotes, brackets or parentheses between it and `index`, are
    /// skipped, so `x["name"]` and `'NAME'` give the name.
    private static func name(before index: Int, in characters: [Character]) -> String {
        var end = skipBack(" \t", from: index, in: characters)
        end = max(skipBack("\"')]", from: end, in: characters), end - 3)
        var start = end
        while start > 0, end - start < maxNameLength, isNameCharacter(characters[start - 1]) { start -= 1 }
        return String(characters[start..<end])
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || "_.-".contains(character)
    }

    /// Where the command that holds `start` ends: at an unquoted `;`, `|` or `&&`, or at
    /// the end of the line. Spaces before that end are left outside.
    private static func segmentEnd(from start: Int, in characters: [Character]) -> Int {
        var index = start
        var quote: Character?
        while index < characters.count {
            let character = characters[index]
            if let open = quote {
                if character == "\\", open == "\"" { index += 1 } else if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ";" || character == "|" || (character == "&" && index + 1 < characters.count && characters[index + 1] == "&") {
                break
            }
            index += 1
        }
        return max(skipBack(" \t", from: min(index, characters.count), in: characters), start)
    }

    /// The index after the double-quoted string that opens at `start`: after its closing
    /// quote, or past the line's end when it has none.
    private static func stringEnd(from start: Int, in characters: [Character]) -> Int {
        var index = start + 1
        while index < characters.count {
            if characters[index] == "\\" {
                index += 2
            } else if characters[index] == "\"" {
                return index + 1
            } else {
                index += 1
            }
        }
        return characters.count + 1
    }

    // MARK: - Shapes

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants of this file: one that does not compile fails every test.
        try! NSRegularExpression(pattern: pattern)
    }

    /// Secrets known by their shape, each with what replaces it:
    /// - everything after `Bearer`;
    /// - a URL's user part, up to the last `@` of its word (so a password with an `@` goes whole);
    /// - the path of a webhook URL (`/services/…`, `/api/webhooks/…`, `/webhook/…`, `/hooks/…`);
    /// - tokens by prefix, and JWTs.
    private static let shapes: [(expression: NSRegularExpression, template: String)] = [
        (expression(#"(?i)\b(bearer[ \t]+)\S.*"#), "$1" + redacted),
        (expression(#"([A-Za-z][A-Za-z0-9+.-]{0,31}://)[^\s"'<>]*@"#), "$1" + redacted + "@"),
        (expression(#"(?i)(https?://[^\s/"'<>]+/(?:services|api/webhooks|webhooks?|hooks)/)[^\s"'<>]+"#), "$1" + redacted),
        (expression(
            #"\b(?:sk-|rk-)[A-Za-z0-9_-]{8,}|\bgh[pousr]_[A-Za-z0-9]{8,}|\bgithub_pat_[A-Za-z0-9_]{8,}|\bxox[a-z]-[A-Za-z0-9-]{8,}"#
                + #"|\bAKIA[0-9A-Z]{16}\b|\bAIza[0-9A-Za-z_-]{20,}|\bglpat-[A-Za-z0-9_-]{8,}|\bsk_(?:live|test)_[A-Za-z0-9]{8,}"#
                + #"|\bnpm_[A-Za-z0-9]{20,}|\bhf_[A-Za-z0-9]{20,}"#), redacted),
        (expression(#"\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]*"#), redacted),
    ]

    /// Text with tokens redacted by shape alone (no names): for keys and names that are shown.
    static func hideTokens(_ text: String) -> String {
        var output = text
        for shape in shapes {
            output = shape.expression.stringByReplacingMatches(
                in: output, range: NSRange(location: 0, length: (output as NSString).length), withTemplate: shape.template)
        }
        return redactRuns(output)
    }

    /// Long runs of the base64 alphabet (`A-Z a-z 0-9 + / _ -`, with any `=` after).
    private static func redactRuns(_ line: String) -> String {
        let characters = Array(line)
        var output = ""
        var index = 0
        while index < characters.count {
            var end = index
            while end < characters.count, isTokenCharacter(characters[end]) { end += 1 }
            guard end > index else {
                output.append(characters[index])
                index += 1
                continue
            }
            if looksRandom(characters[index..<end]) {
                while end < characters.count, characters[end] == "=" { end += 1 }
                output += redacted
            } else {
                output += String(characters[index..<end])
            }
            index = end
        }
        return output
    }

    private static func isTokenCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "+/_-".contains(character))
    }

    /// Whether a run of token characters reads as a secret, not as a word or a path: a part
    /// between slashes of `minTokenLength` or more with a digit in it; or, for a run with
    /// slashes that long, two digits, two capitals and two small letters with at most one
    /// slash in sixteen characters (base64 has few; a path has many).
    private static func looksRandom(_ run: ArraySlice<Character>) -> Bool {
        guard run.count >= minTokenLength else { return false }
        let parts = run.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains(where: { $0.count >= minTokenLength && $0.contains(where: \.isNumber) }) { return true }
        guard parts.count > 1 else { return false }
        return run.filter(\.isNumber).count >= 2 && run.filter(\.isUppercase).count >= 2 && run.filter(\.isLowercase).count >= 2
            && parts.count - 1 <= run.count / 16
    }
}
