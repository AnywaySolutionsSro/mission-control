import Foundation
import Testing
@testable import MCHost

/// `~/.codex/config.toml` is read by a line scanner, never a parser: tables and keys are
/// kept, a value is shown only on the allowlist, and what the scanner cannot read shows no
/// value at all.
@Suite struct TomlOutlineTests {
    static let shown = ["model", "mcp_servers.*.command", "projects.*.trust_level", "sandbox_mode", "approval_policy"]

    @Test func theTomlScannerKeepsTablesAndKeysAndHidesValues() throws {
        let outline = TomlOutline.outline(try fixtureText("config.toml").replacingOccurrences(of: "__PROJECT__", with: "/tmp/demo"), shown: Self.shown)
        #expect(outline.contains("[providers.x]\napi_key = ‹redacted›"))
        #expect(outline.hasPrefix("model = \"gpt-5\"\nmodel_reasoning_effort = ‹redacted›\napproval_policy = \"on-request\"\nsandbox_mode = \"workspace-write\"\n"))
        #expect(outline.contains("[projects.\"/tmp/demo\"]\ntrust_level = \"trusted\""))
        #expect(outline.contains("[mcp_servers.search]\ncommand = \"/usr/local/bin/search-mcp\"\nargs = ‹redacted›\n[mcp_servers.search.env]\nSEARCH_API_KEY = ‹redacted›"))
        #expect(outline.contains("[mcp_servers.remote]\nurl = ‹redacted›\nbearer_token_env_var = ‹redacted›"))
        expectNoSecret(outline)
        // Comments are not shown: they may hold a value that was commented out.
        #expect(!outline.contains("#") && !outline.contains("asked each time"))
    }

    @Test func aMultiLineTomlStringIsRedactedWhole() throws {
        let outline = TomlOutline.outline(try fixtureText("config.toml"), shown: ["notes.banner", "notes.second", "second", "notes.after"])
        #expect(outline.contains("[notes]\nbanner = ‹redacted›\nafter = 1\n"))
        #expect(!outline.contains("second"))
        // One that closes on its own line, a literal one, and one never closed.
        #expect(TomlOutline.outline("a = \"\"\"x FAKE1\"\"\"\nb = 2", shown: ["a", "b"]) == "a = ‹redacted›\nb = 2")
        #expect(TomlOutline.outline("a = '''\nFAKE2\n'''\nb = 2", shown: ["a", "b"]) == "a = ‹redacted›\nb = 2")
        #expect(TomlOutline.outline("a = \"\"\"\nmodel = \"FAKE3\"\n", shown: ["a", "model"]) == "a = ‹redacted›")
        // A list or an inline table over several lines.
        #expect(TomlOutline.outline("a = [\n \"FAKE4\", [\"]\"],\n]\nb = { x = \"FAKE5\" }\nc = {\n d = \"FAKE6\" }\nmodel = \"m\"", shown: ["a", "b", "c", "d", "model"])
            == "a = ‹redacted›\nb = ‹redacted›\nc = ‹redacted›\nmodel = \"m\"")
    }

    @Test func aLineTheScannerDoesNotUnderstandShowsNoValue() throws {
        let outline = TomlOutline.outline(try fixtureText("config.toml"), shown: Self.shown)
        #expect(outline.hasSuffix("after = ‹redacted›\n‹a line that was not understood›"))
        let cases = [
            "model = \"unterminated FAKE": "model = ‹redacted›",
            "model = \"a\" trailing FAKE": "model = ‹redacted›",
            "model = bare word FAKE": "model = ‹redacted›",
            "model = 'lit' # fine": "model = \"lit\"",
            "model = 'unterminated FAKE": "model = ‹redacted›",
            "model = 12 # note": "model = 12",
            "model = 0123456789abcdef0123456789abcdefFAKE": "model = ‹redacted›",
            "model = true": "model = true",
            "model =": "model = ‹redacted›",
            "= \"FAKE\"": "‹a line that was not understood›",
            "\"model = FAKE": "‹a line that was not understood›",
            "model.\"x y\" = 1": "model.\"x y\" = ‹redacted›",
            "[broken\nmodel = \"FAKE\"": "‹a line that was not understood›\nmodel = ‹redacted›",
            "[]\nmodel = \"FAKE\"": "‹a line that was not understood›\nmodel = ‹redacted›",
            "[[servers]]\nmodel = \"x\"": "[[servers]]\nmodel = \"x\"",
            "[[servers]\nmodel = \"x\"": "‹a line that was not understood›\nmodel = ‹redacted›",
            "[a b]": "‹a line that was not understood›",
            "[a] junk": "‹a line that was not understood›",
            "[a] # fine": "[a]",
            "[": "‹a line that was not understood›",
            "model.": "‹a line that was not understood›",
            "model = \"a\\\"b\\\\c\\n\"": "model = \"a\"b\\c\\n\"",
            "model = \"ends\\": "model = ‹redacted›",
            "model = # nothing": "model = ‹redacted›",
            "x = [ \"open FAKE\n]\nmodel = \"m\"": "x = ‹redacted›\nmodel = \"m\"",
            "x = [ # c ]\n]\nmodel = \"m\"": "x = ‹redacted›\nmodel = \"m\"",
            "x = [\n [\n ]\n]\nmodel = \"m\"": "x = ‹redacted›\nmodel = \"m\"",
            "FAKE one\nFAKE two\n\n# c\nFAKE three": "‹a line that was not understood›",
            "api_token = \"plain\"": "api_token = ‹redacted›",
            "model = \"sk-ant-FAKE0123456789\"": "model = \"‹redacted›\"",
        ]
        for (text, expected) in cases {
            #expect(TomlOutline.outline(text, shown: ["model", "api_token", "servers.model"]) == expected, "\(text)")
        }
        #expect(TomlOutline.outline("", shown: []) == "(empty)")
    }

    @Test func aHostileFileIsBounded() {
        let many = String(repeating: "k = 1\n", count: TomlScanner.maxLines + 500)
        let lines = TomlOutline.outline(many, shown: ["k"]).split(separator: "\n")
        #expect(lines.count == TomlScanner.maxLines + 1 && lines.last == "… more not shown")
        // A long line is cut before it is scanned, so its string never closes: no value.
        let long = "model = \"" + String(repeating: "x", count: 2 * TomlScanner.maxLineBytes) + "\""
        #expect(TomlOutline.outline(long, shown: ["model"]) == "model = ‹redacted›")
        // Keys are cleaned and cut; a table name that is a token is not shown.
        let hostile = "[\"a\u{1B}[31m\u{202E}b\"]\n[\"ghp_FAKE0123456789abcdefghij0123456789\"]\n" + String(repeating: "k", count: 600) + " = 1"
        let shown = TomlOutline.outline(hostile, shown: [])
        #expect(!shown.contains("\u{1B}") && !shown.contains("\u{202E}") && !shown.contains("ghp_FAKE"))
        #expect(shown.split(separator: "\n").allSatisfy { $0.utf8.count < 400 })
    }

    @Test func theScannerReportsWhatItRead() {
        let scan = TomlScanner.scan("a = 1\n[t.\"u v\"]\nb.c = \"x\"\njunk\n[[list]]\nd = [1]\n")
        #expect(scan.items == [
            .pair(table: [], key: ["a"], value: .bare("1")),
            .table(["t", "u v"], isArray: false),
            .pair(table: ["t", "u v"], key: ["b", "c"], value: .string("x")),
            .unknown(line: 4),
            .table(["list"], isArray: true),
            .pair(table: ["list"], key: ["d"], value: .hidden),
        ])
        #expect(!scan.cut)
        #expect(scan.strings(under: ["t", "u v"]) == [["b", "c"]: "x"])
        #expect(scan.strings(under: ["t"]) == [["u v", "b", "c"]: "x"])
        // After a table header that cannot be read, keys belong to no table.
        let lost = TomlScanner.scan("[bad\nx = \"y\"")
        #expect(lost.items == [.unknown(line: 1), .pair(table: nil, key: ["x"], value: .string("y"))])
        #expect(lost.strings(under: []).isEmpty)
    }
}
