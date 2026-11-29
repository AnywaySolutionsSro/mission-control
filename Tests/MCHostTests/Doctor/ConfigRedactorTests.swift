import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The two filters every doctor read passes: an allowlist of key paths, and redaction of
/// anything shaped like a secret on top of it.
@Suite struct ConfigRedactorTests {
    static func outline(command: String) -> String {
        ConfigRedactor.outline(
            json: .object(["hooks": .object(["Stop": .array([.object(["hooks": .array([.object(["command": .string(command)])])])])])]),
            shown: ["hooks.*.*.hooks.*.command"])
    }

    @Test func onlyAllowlistedValuesAreShown() throws {
        let json = try jsonValue(#"{"model":"gpt-5","api":{"key":"abc"},"hooks":{"Stop":[{"hooks":[{"command":"node ~/.codex/hooks/a.js"}]}]}}"#)
        #expect(ConfigRedactor.outline(json: json, shown: ["model", "hooks.*.*.hooks.*.command"]) ==
            "model: \"gpt-5\"\napi.key: ‹redacted: string, 3 chars›\nhooks.Stop[0].hooks[0].command: \"node ~/.codex/hooks/a.js\"")
        // Nothing is shown without an allowlist, and a pattern matches whole paths only.
        let hidden = ConfigRedactor.outline(json: json, shown: [])
        #expect(!hidden.contains("gpt-5") && !hidden.contains("node"))
        #expect(!ConfigRedactor.outline(json: json, shown: ["hooks.*", "hooks.*.*.hooks.*", "command", "*"]).contains("node"))
        #expect(ConfigRedactor.outline(json: json, shown: ["*"]).contains("model: \"gpt-5\""))
    }

    @Test func aSecretLookingValueIsRedactedEvenOnAShownPath() {
        for value in ["sk-ant-FAKE0123456789", "ghp_FAKE0123456789abcdefghij0123456789", "Bearer abc.def.ghi", String(repeating: "a1B2", count: 10)] {
            #expect(!Self.outline(command: "curl -H 'Authorization: \(value)' x").contains(value))
            #expect(!Self.outline(command: "send \(value)").contains(value), "\(value)")
        }
        #expect(Self.outline(command: "curl -H 'Authorization: abc' x") == "hooks.Stop[0].hooks[0].command: \"curl -H 'Authorization: ‹redacted›\"")
        // Hidden characters cannot split a token for the scan and then vanish.
        #expect(!Self.outline(command: "send sk-\u{200B}ant-FAKE0123456789").contains("FAKE"))
        #expect(ConfigRedactor.outline(json: .object(["to\u{200B}ken": .string("plain")]), shown: ["to\u{200B}ken"]) == "token: ‹redacted: string, 5 chars›")
        // A shown path whose own key names a secret shows nothing of the value.
        let named = ConfigRedactor.outline(json: .object(["api_token": .string("plain")]), shown: ["api_token"])
        #expect(named == "api_token: ‹redacted: string, 5 chars›")
    }

    @Test func everyKindOfValueHasItsPlaceholder() {
        #expect(ConfigRedactor.placeholder(for: .string(String(repeating: "x", count: 40))) == "‹redacted: string, 40 chars›")
        #expect(ConfigRedactor.placeholder(for: .number(12)) == "‹redacted: number›")
        #expect(ConfigRedactor.placeholder(for: .bool(true)) == "‹redacted: boolean›")
        #expect(ConfigRedactor.placeholder(for: .null) == "‹redacted: null›")
        #expect(ConfigRedactor.placeholder(for: .array([.string("a"), .null])) == "‹redacted: list, 2 items›")
        #expect(ConfigRedactor.placeholder(for: .object(["a": .null])) == "‹redacted: object, 1 keys›")
    }

    @Test func theOutlineShowsScalarsThenContainersInNameOrder() {
        let json = JSONValue.object([
            "b": .number(2), "a": .bool(true), "n": .null, "big": .number(1.5), "list": .array([]), "map": .object([:]),
            "deep": .object(["z": .array([.string("one"), .number(3)])]),
        ])
        #expect(ConfigRedactor.outline(json: json, shown: ["a", "b", "n", "big", "deep.z.*"]) ==
            "a: true\nb: 2\nbig: 1.5\nn: null\ndeep.z[0]: \"one\"\ndeep.z[1]: 3\nlist: []\nmap: {}")
        #expect(ConfigRedactor.outline(json: .string("top"), shown: ["*"]) == "(value): ‹redacted: string, 3 chars›")
        // A list's items are matched by "*" only, and take the list's name; an empty container on a shown path is still empty.
        #expect(ConfigRedactor.outline(json: .array([.number(1), .bool(false)]), shown: ["*"]) == "[0]: 1\n[1]: false")
        #expect(ConfigRedactor.outline(json: json, shown: ["deep.z.0", "list", "map"]) ==
            "a: ‹redacted: boolean›\nb: ‹redacted: number›\nbig: ‹redacted: number›\nn: ‹redacted: null›\n"
            + "deep.z[0]: ‹redacted: string, 3 chars›\ndeep.z[1]: ‹redacted: number›\nlist: []\nmap: {}")
        #expect(ConfigRedactor.outline(json: .object(["tokens": .array([.string("plain")])]), shown: ["tokens.*"]) == "tokens[0]: ‹redacted: string, 5 chars›")
        #expect(ConfigRedactor.outline(json: .object([:]), shown: []) == "(value): {}")
    }

    @Test func aHostileOutlineIsBoundedAndInert() {
        // Deep nesting stops at a fixed depth; a huge object stops at a fixed number of lines.
        var deep = JSONValue.string("FAKEDEEP")
        for _ in 0..<100 { deep = .object(["k": deep]) }
        let nested = ConfigRedactor.outline(json: deep, shown: [[String](repeating: "k", count: 100).joined(separator: ".")])
        #expect(!nested.contains("FAKEDEEP") && nested.contains("‹redacted: object, 1 keys›"))
        let wide = JSONValue.object(Dictionary(uniqueKeysWithValues: (0..<5000).map { ("k\($0)", JSONValue.number(1)) }))
        let lines = ConfigRedactor.outline(json: wide, shown: []).split(separator: "\n")
        #expect(lines.count == ConfigRedactor.maxOutlineLines + 1 && lines.last == "… more not shown")
        // A key is shown, so it is cleaned, cut, and never a token.
        let keys = JSONValue.object([
            "a\u{1B}[31mred\u{202E}": .number(1), String(repeating: "k", count: 500): .number(2),
            "ghp_FAKE0123456789abcdefghij0123456789": .number(3),
        ])
        let shown = ConfigRedactor.outline(json: keys, shown: [])
        #expect(!shown.contains("\u{1B}") && !shown.contains("\u{202E}") && !shown.contains("ghp_FAKE"))
        #expect(shown.split(separator: "\n").allSatisfy { $0.utf8.count < 300 })
        // A long shown value is cut; a multi-line one is one line.
        let long = ConfigRedactor.outline(json: .object(["model": .string(String(repeating: "word ", count: 400) + "\nnext")]), shown: ["model"])
        #expect(long.utf8.count < 700 && !long.contains("\n"))
    }

    @Test func scriptLinesWithSecretAssignmentsAreRedacted() {
        #expect(ConfigRedactor.redactLine("export API_TOKEN=abc123") == "export API_TOKEN=‹redacted›")
        // Once a name is known as secret, nothing after it in its command survives in part.
        let cases = [
            "PASSWORD='two words' next": "PASSWORD=‹redacted›",
            "db_password = \"a \\\" b\"; run": "db_password = ‹redacted›; run",
            "A_TOKEN=x && echo ok | cat": "A_TOKEN=‹redacted› && echo ok | cat",
            "const apiKey = getKey()": "const apiKey = ‹redacted›",
            "\"client_secret\": \"abc\", \"model\": \"x\"": "\"client_secret\": ‹redacted›",
            "passphrase: several plain words": "passphrase: ‹redacted›",
            "curl -H \"X-Auth-Token: abc\" https://example.com": "curl -H \"X-Auth-Token: ‹redacted›",
            "tool --token abc123 --verbose": "tool --token ‹redacted›",
            "tool --api-key=abc123 run": "tool --api-key=‹redacted›",
            "tool --user=alice:hunter2 run": "tool --user=‹redacted›",
            "curl -u alice:hunter2 https://example.com": "curl -u ‹redacted›",
            "git clone https://alice:hunter2@example.com/r.git": "git clone https://‹redacted›@example.com/r.git",
            "Authorization: Basic YWxhZGRpbjpvcGVu": "Authorization: ‹redacted›",
            "say Bearer abc.def and more": "say Bearer ‹redacted›",
            "-----BEGIN OPENSSH PRIVATE KEY-----": "‹redacted›",
            "TOKEN=": "TOKEN=",
            "TOKEN=; next": "TOKEN=; next",
            "--token": "--token",
            "--token --verbose": "--token --verbose",
            "if (token === expected) {": "if (token === ‹redacted›",
        ]
        for (line, expected) in cases {
            #expect(ConfigRedactor.redactLine(line) == expected, "\(line)")
        }
    }

    @Test func tokensAreRedactedByShape() {
        let tokens = [
            "sk-ant-FAKE0123456789", "sk-proj-FAKE01234567", "ghp_FAKE0123456789abcdefghij0123456789", "github_pat_FAKE0123456789",
            "xoxb-1234-FAKE-abcdef", "AKIAFAKE0123456789AB", "AIzaFAKE0123456789abcdefghij", "glpat-FAKE0123456789",
            "eyJhbGciOiJI.eyJzdWIiOiIx.FAKEsig", String(repeating: "a1B2", count: 10), String(repeating: "0f", count: 20),
            "FAKE0123456789abcdefFAKE0123456789ab+/==", "123e4567-e89b-12d3-a456-426614174000",
        ]
        for token in tokens {
            let line = ConfigRedactor.redactLine("run \(token) now")
            #expect(line == "run ‹redacted› now", "\(token)")
            #expect(ConfigRedactor.isSecretLooking(key: "command", value: "run \(token) now"), "\(token)")
        }
    }

    @Test func ordinaryLinesAreLeftAsTheyAre() {
        let lines = [
            "node ~/.claude/plugins/cache/ecc/hooks/run.js pre", "#!/usr/bin/env node", "echo ok && exit 0",
            "/Users/someone/code/project/scripts/hooks/run-hook-and-report --quiet", "const input = JSON.parse(text)",
            "https://example.com/a/b?x=1", "at 12:30 run: the thing", "aSecretLookingValueIsRedactedEvenOnAShownPathButHasNoDigit",
            "--------------------------------------------", "", "   ", "model = \"gpt-5\"",
        ]
        for line in lines {
            #expect(ConfigRedactor.redactLine(line) == line, "\(line)")
            #expect(!ConfigRedactor.isSecretLooking(key: "command", value: line), "\(line)")
        }
        #expect(ConfigRedactor.isSecretLooking(key: "API_KEY", value: "x") && ConfigRedactor.isSecretLooking(key: "x-auth", value: "x"))
        #expect(ConfigRedactor.isSecretLooking(key: "Password", value: "") && !ConfigRedactor.isSecretLooking(key: "model", value: "opus"))
    }

    @Test func aLongRandomRunIsATokenAndAPathIsNot() {
        // 32 or more of the base64 alphabet with a digit is a token, with or without "/".
        #expect(ConfigRedactor.redactLine("x Zm9vYmFyMTIzNDU2Nzg5MGFiY2RlZmdoaWprbG1ub3A= y") == "x ‹redacted› y")
        #expect(ConfigRedactor.redactLine("k9Lw2/Qx7Zt4Vb1Nc8Mh3Jd6Rf0Gs5Ty/Ua2We9 end") == "‹redacted› end")
        // 31 characters is not, and a path of ordinary names is not.
        #expect(ConfigRedactor.redactLine("a1" + String(repeating: "b", count: 29)) == "a1" + String(repeating: "b", count: 29))
        #expect(ConfigRedactor.redactLine("src/app/models/v2/user/profile/settings/index") == "src/app/models/v2/user/profile/settings/index")
        // A path with one long random name in it is.
        #expect(ConfigRedactor.redactLine("cache/" + String(repeating: "a1B2", count: 10) + "/x") == "‹redacted›")
    }

    @Test func aHugeLineIsCutBeforeItIsScanned() {
        let line = String(repeating: "a=b ", count: 100_000) + "API_TOKEN=FAKELATE"
        let redacted = ConfigRedactor.redactLine(line)
        #expect(redacted.utf8.count <= ConfigRedactor.maxLineBytes && !redacted.contains("FAKELATE"))
        // Text of many lines is redacted line by line, and its line count is kept.
        let text = ConfigRedactor.redact("one\nexport API_TOKEN=FAKEA\r\nthree")
        #expect(text == "one\nexport API_TOKEN=‹redacted›\nthree")
    }

    @Test func aConfigLineKeepsItsKeysAndNoValue() {
        let cases = [
            #"    "GITHUB_TOKEN": "ghp_FAKE0123456789abcdefghij0123456789","#: #"    "GITHUB_TOKEN": "‹redacted›","#,
            #"  "env": {"PLAIN": "FAKEPLAIN", "n": 12, "on": true},"#: #"  "env": {"PLAIN": "‹redacted›", "n": ‹redacted›, "on": ‹redacted›},"#,
            #"  "args": ["-y", "a \" b", "FAKEARG"]"#: #"  "args": ["‹redacted›", "‹redacted›", "‹redacted›"]"#,
            #"  "cut": "FAKECUT no closing quote"#: #"  "cut": "‹redacted›"#,
            #"  "command""#: #"  "‹redacted›""#,
            "}": "}",
            "  \"spaced\" \t: \"FAKESPACED\"": "  \"spaced\" \t: \"‹redacted›\"",
            // Outside strings only the structure stays: a bare word, a number, a comment and a single-quoted string go.
            "API_TOKEN=FAKEBARE": "‹redacted›",
            #"  "a": FAKEBARE, "pin": 123456"#: #"  "a": ‹redacted›, "pin": ‹redacted›"#,
            "  // FAKECOMMENT about this": "  ‹redacted› ‹redacted› ‹redacted› ‹redacted›",
            "  'single': 'FAKESINGLE'": "  ‹redacted›: ‹redacted›",
            "plain = FAKETOML": "‹redacted› ‹redacted› ‹redacted›",
            // A key is kept, but never one that is a token.
            #""ghp_FAKE0123456789abcdefghij0123456789": 1"#: #""‹redacted›": ‹redacted›"#,
        ]
        for (line, expected) in cases {
            #expect(ConfigRedactor.keysOnly(line) == expected, "\(line)")
        }
    }

    /// What the review probed: each line holds an invented secret, and none is left of it.
    @Test func noProbedSecretSurvivesALine() {
        let lines = [
            // Names: short words, folded width and case, password tools, credential flags.
            "GH_PAT=FAKEPAT1", "user.pin: FAKEPIN", "X-Hub-Sig: FAKESIG", "MYPASS=FAKEPASS", "sshpass=FAKE", "db_pw = FAKEPW",
            "ＴＯＫＥＮ=FAKEWIDE", "Tökén: FAKEDIACRITIC", "mysql -u root -pFAKEATTACHED db", "mysql -p FAKENEXT db",
            "sshpass -p FAKESSH ssh host", "redis-cli -a FAKEREDIS ping", "mysqldump -ppasswordFAKE db", "tool --password=FAKEFLAG run",
            "tool --pat FAKEPATFLAG", "curl --user=alice:FAKEUSERFLAG https://example.com",
            // URLs: a user part without a colon, an @ in the password, a webhook's path.
            "curl https://FAKEUSERINFO@example.com/x", "git clone https://bob:FAKE@PART@example.com/r.git",
            "curl -X POST https://hooks.slack.com/services/T000FAKE/B000FAKE/FAKEHOOKTOKEN",
            "curl https://discord.com/api/webhooks/1234/FAKEDISCORD", "curl https://ci.example.com/webhook/FAKEGENERIC",
            // No partial redaction: several words, a second quoted piece, a substitution, a later flag.
            "PASSWORD=two FAKEWORDS here", "token: \"a\" \"FAKEREST\"", "API_KEY=abc$(cat FAKEFILE) FAKETAIL",
            "tool --token abc FAKEAFTERFLAG", "Authorization: Basic abc FAKEAFTERHEADER", "say Bearer abc FAKEAFTERBEARER",
            "export SECRET='a'\"FAKEJOINED\"",
            // Subscript and call assignments.
            "x[\"api_key\"] = \"FAKESUBSCRIPT\"", "os.environ['TOKEN'] = 'FAKEENVIRON'", "os.environ.setdefault(\"TOKEN\", \"FAKECALL\")",
            "process.env.SECRET_KEY = \"FAKEPROCESS\"", "setenv('API_TOKEN', 'FAKESETENV', 1)", "config.set( \"password\" , FAKESPACEDCALL )",
            "args: [\"--token\", \"FAKEARRAY\"]",
        ]
        for line in lines {
            #expect(!ConfigRedactor.redactLine(line).contains("FAKE"), "\(line)")
            #expect(ConfigRedactor.isSecretLooking(key: "command", value: line), "\(line)")
        }
        // What is not a secret's introduction stays.
        for line in ["a, b", "\"plain\", value", "mysql --host db -P 3306", "ls -p -a", "x - y", "path = /usr/bin", "pattern: abc", "spinner: on"] {
            #expect(ConfigRedactor.redactLine(line) == line, "\(line)")
        }
        #expect(ConfigRedactor.isSecretName("GH_PAT") && ConfigRedactor.isSecretName("pin") && ConfigRedactor.isSecretName("ＰＡＳＳ") && ConfigRedactor.isSecretName("sig-1"))
        #expect(!ConfigRedactor.isSecretName("path") && !ConfigRedactor.isSecretName("spinner") && !ConfigRedactor.isSecretName("design"))
    }

    @Test func aSecretThatSpansLinesGoesWhole() {
        // A backslash continues a redacted line: the next line goes too, and the one after it.
        #expect(ConfigRedactor.redact("export API_TOKEN=\\\nFAKENEXT\\\nFAKETHIRD\necho done") == "export API_TOKEN=‹redacted›\n‹redacted›\n‹redacted›\necho done")
        #expect(ConfigRedactor.redact("curl -H 'Authorization: x' \\\n  --data FAKEDATA") == "curl -H 'Authorization: ‹redacted›\n‹redacted›")
        // A continued line with nothing redacted leaves the next one alone.
        #expect(ConfigRedactor.redact("echo one \\\n  two") == "echo one \\\n  two")
        // A key block is redacted from BEGIN to END, whatever its lines look like, and to the end when it never closes.
        let pem = "before\n-----BEGIN PRIVATE KEY-----\nFAKEshort\nline two FAKE\n-----END PRIVATE KEY-----\nafter"
        #expect(ConfigRedactor.redact(pem) == "before\n‹redacted›\n‹redacted›\n‹redacted›\n‹redacted›\nafter")
        #expect(ConfigRedactor.redact("x\n-----BEGIN KEY-----\nFAKE\nmore") == "x\n‹redacted›\n‹redacted›\n‹redacted›")
        #expect(ConfigRedactor.redact("-----BEGIN A----- FAKE -----END A-----\nafter") == "‹redacted›\nafter")
        // The same state serves another line function.
        #expect(ConfigRedactor.redact(lines: ["\"k\": 1 \\", "FAKE"], with: ConfigRedactor.keysOnly) == ["\"k\": ‹redacted› ‹redacted›", "‹redacted›"])
    }

    @Test func aPermissionRuleShowsItsToolAndFirstWordOnly() {
        let rules = [
            "Bash(mysql -u root -pFAKERULE:*)": "Bash(mysql …)", "Bash(git status)": "Bash(git …)", "Bash(ls)": "Bash(ls)", "Read": "Read",
            "Read(~/.zshrc)": "Read(~/.zshrc)", "WebFetch(domain:example.com)": "WebFetch(domain …)", "Bash(mysql:-pFAKECOLON)": "Bash(mysql …)",
            "Bash(TOKEN=FAKEASSIGN cmd)": "Bash(…)", "Bash(curl https://u:FAKEURL@h)": "Bash(curl …)", "Bash()": "Bash(…)", "Bash(": "Bash(…)",
            "mcp__github__create_issue": "mcp__github__create_issue", "not a rule FAKEFREE": "…", "": "…", "(FAKENOTOOL)": "…",
            "Bash(\(String(repeating: "w", count: 65)) x)": "Bash(…)", String(repeating: "T", count: 65): "…",
            "Bash(ghp_FAKE0123456789abcdefghij0123456789 x)": "Bash(‹redacted› …)",
        ]
        for (rule, expected) in rules {
            #expect(ConfigRedactor.ruleSummary(rule) == expected, "\(rule)")
        }
        #expect(ConfigRedactor.firstWord("~/bin/status.sh --token FAKESTATUS") == "~/bin/status.sh …")
        #expect(ConfigRedactor.firstWord("statusline") == "statusline" && ConfigRedactor.firstWord("A=FAKE b") == "…" && ConfigRedactor.firstWord("  ") == "…")
        let json = JSONValue.object([
            "permissions": .object(["allow": .array([.string("Bash(curl -H 'X: FAKEALLOW' x)"), .number(3)]), "deny": .array([.string("Read(./notes.txt FAKEREST)")])]),
            "statusLine": .object(["command": .string("node s.js FAKEARG"), "type": .string("command")]),
            "secretLine": .string("plain"),
        ])
        let outline = ConfigRedactor.outline(
            json: json, shown: ["statusLine.type"], rules: ["permissions.allow.*", "permissions.deny.*"], firstWords: ["statusLine.command", "secretLine"])
        #expect(outline == "secretLine: ‹redacted: string, 5 chars›\npermissions.allow[0]: \"Bash(curl …)\"\npermissions.allow[1]: ‹redacted: number›\n"
            + "permissions.deny[0]: \"Read(./notes.txt …)\"\nstatusLine.command: \"node …\"\nstatusLine.type: \"command\"")
    }

}
