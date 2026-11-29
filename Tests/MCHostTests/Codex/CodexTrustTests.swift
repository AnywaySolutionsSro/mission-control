import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `CodexTrust`: reads only, and anything it cannot read is untrusted.
@Suite struct CodexTrustTests {
    private func text(_ cwd: String, _ toml: String) -> CodexTrust.Level {
        CodexTrust.level(cwd: cwd, configText: toml)
    }

    @Test func trustIsReadFromTheProjectsTable() {
        let toml = "[projects.\"/Users/x/code/app\"]\ntrust_level = \"trusted\"\n"
        #expect(CodexTrust.level(cwd: "/Users/x/code/app", configText: toml) == .trusted)
        #expect(CodexTrust.level(cwd: "/Users/x/code/app/sub", configText: toml) == .trusted)
        #expect(CodexTrust.level(cwd: "/Users/x/code/application", configText: toml) == .untrusted)
        #expect(CodexTrust.level(cwd: "/a", configText: nil) == .untrusted)
        #expect(CodexTrust.level(cwd: "/a", configText: "[projects.\"/a\"]\ntrust_level = \"untrusted\"\n") == .untrusted)
    }

    @Test func theNearestEntryDecides() {
        let toml = """
        model = "gpt-6.2-astra"

        [projects."/work"]
        trust_level = "trusted"

        [projects."/work/vendor"]
        trust_level = "untrusted"

        [projects.'/work/vendor/ours']
        trust_level = 'trusted'

        [mcp_servers.zoo]
        command = "zoo"
        """
        #expect(text("/work", toml) == .trusted)
        #expect(text("/work/app/deep", toml) == .trusted)
        #expect(text("/work/vendor", toml) == .untrusted)
        #expect(text("/work/vendor/lib", toml) == .untrusted)
        #expect(text("/work/vendor/ours/x", toml) == .trusted)
        #expect(text("/workshop", toml) == .untrusted)
        #expect(text("/", toml) == .untrusted)
        // The root as an entry covers everything under it, unless a nearer one says otherwise.
        let root = "[projects.\"/\"]\ntrust_level = \"trusted\"\n[projects.\"/tmp\"]\ntrust_level = \"untrusted\"\n"
        #expect(text("/anything/at/all", root) == .trusted)
        #expect(text("/", root) == .trusted)
        #expect(text("/tmp/x", root) == .untrusted)
    }

    @Test func aFolderThatIsNotAPlainAbsolutePathIsUntrusted() {
        let toml = "[projects.\"/work\"]\ntrust_level = \"trusted\"\n"
        for cwd in ["", "work", "./work", "/work/../etc", "/work/./app", "/work/..", "~/work", "-/work", "/work\u{202E}", "/Work", "/wörk"] {
            #expect(text(cwd, toml) == .untrusted, "\(cwd)")
        }
        // Slashes that change nothing are folded.
        #expect(text("/work/", toml) == .trusted)
        #expect(text("//work//app", toml) == .trusted)
        #expect(text("/" + String(repeating: "a", count: CodexTrust.maxPathBytes), toml) == .untrusted)
        // An entry that is not a plain absolute path trusts nothing.
        #expect(text("/work", "[projects.\"work\"]\ntrust_level = \"trusted\"\n") == .untrusted)
        #expect(text("/work/app", "[projects.\"/work/app/..\"]\ntrust_level = \"trusted\"\n") == .untrusted)
    }

    @Test func onlyTheFormCodexWritesIsRead() {
        let trusted = [
            "[projects.\"/a\"]\ntrust_level = \"trusted\"",
            "  [projects.\"/a\"]   # mine\n\ttrust_level=\"trusted\" # yes\n",
            "[projects.\"/a\"]\r\ntrust_level = \"trusted\"\r\n",
            "[projects.'/a']\nother = 1\ntrust_level = 'trusted'\n",
            "[projects.\"/a\"]\ntrust_level = \"untrusted\"\ntrust_level = \"trusted\"\n",
            "[projects.\"/a\"]\nnote = \"a # is not a comment here\"\ntrust_level = \"trusted\"\n",
            "[projects.\"/a\"]\nnote = 'it\\'\ntrust_level = \"trusted\"\n",
        ]
        for toml in trusted { #expect(text("/a", toml) == .trusted, "\(toml)") }
        #expect(text("/a \"b\\c", "[projects.\"/a \\\"b\\\\c\"]\ntrust_level = \"trusted\"\n") == .trusted)
        #expect(text("/a#b", "[projects.\"/a#b\"]\ntrust_level = \"trusted\"\n") == .trusted)
        let untrusted = [
            "", "trust_level = \"trusted\"\n", "[projects.\"/a\"]\n", "[projects.\"/a\"]\ntrust_level = \"Trusted\"\n",
            "[projects.\"/a\"]\ntrust_level = trusted\n", "[projects.\"/a\"]\ntrust_level \"trusted\"\n",
            "[projects.\"/a\"]\ntrust_level_now = \"trusted\"\n", "[projects.\"/a\"]\n# trust_level = \"trusted\"\n",
            "[projects.\"/a\"]\ntrust_level = \"trusted\" extra\n", "[projects.\"/a\"]\ntrust_level = \"trust\\ted\"\n",
            "[projects.\"/a\"]\ntrust_level = \"trusted\\\"\n", "[projects.\"/a\"]\ntrust_level = \"tru\"sted\"\n",
            "[projects.\"/a\"]\ntrust_level = 'tru'sted'\n", "[projects.\"/a\"]\ntrust_level = \"\n", "[projects.\"/a\"]\ntrust_level = \"trusted'\n",
            // Another table, or another spelling of the table, ends the entry.
            "[projects.\"/a\"]\n[other]\ntrust_level = \"trusted\"\n", "[[projects.\"/a\"]]\ntrust_level = \"trusted\"\n",
            "[projects.\"/a\".sub]\ntrust_level = \"trusted\"\n", "[projects./a]\ntrust_level = \"trusted\"\n",
            "[projects.\"/a\"\ntrust_level = \"trusted\"\n", "[projects.\"\\u002Fa\"]\ntrust_level = \"trusted\"\n",
            "[projects]\n\"/a\" = { trust_level = \"trusted\" }\n", "projects.\"/a\".trust_level = \"trusted\"\n",
            "[ projects.\"/a\"]\ntrust_level = \"trusted\"\n",
        ]
        for toml in untrusted { #expect(text("/a", toml) == .untrusted, "\(toml)") }
    }

    @Test func nothingInsideAMultiLineStringIsRead() {
        let hidden = "[projects.\"/a\"]\ntrust_level = \"trusted\"\n"
        let strings = [
            "notes = \"\"\"\n\(hidden)\"\"\"\n",
            "notes = '''\n\(hidden)'''\n",
            "notes = \"\"\"start\n\(hidden)end\"\"\" # done\n",
            // An escaped quote does not close a basic string; a literal one has no escapes.
            "notes = \"\"\"\n\\\"\"\"\n\(hidden)\"\"\"\n",
            "notes = '''a''' \nmore = '''\n\(hidden)'''\n",
            "notes = \"\"\"a\"\"\" + \"\"\"\n\(hidden)\"\"\"\n",
            "notes = \"\"\"\n\(hidden)",
            "[projects.\"/a\"]\ntrust_level = \"\"\"trusted\"\"\"\n",
        ]
        for toml in strings { #expect(text("/a", toml) == .untrusted, "\(toml)") }
        // What follows a closed string is config again, and quotes inside one-line strings open nothing.
        #expect(text("/a", "notes = \"\"\"\nhello\n\"\"\"\n\(hidden)") == .trusted)
        #expect(text("/a", "notes = '''\n\\'''\n\(hidden)") == .trusted)
        #expect(text("/a", "a = \"it's '''fine'''\"\nb = 'say \"\"\"hi\"\"\"'\nc = \"\" # ''' not a string\n\(hidden)") == .trusted)
        #expect(CodexTrust.plainLines("a = 1\nb = \"\"\"x\ny\n\"\"\"\nc = 2") == ["a = 1", "c = 2"])
    }

    @Test func aConfigTooLongToReadIsUntrusted() {
        let entry = "[projects.\"/a\"]\ntrust_level = \"trusted\"\n"
        let filler = String(repeating: "# filler\n", count: (CodexTrust.maxConfigBytes - entry.utf8.count) / 9)
        #expect((filler + entry).utf8.count <= CodexTrust.maxConfigBytes)
        #expect(text("/a", filler + entry) == .trusted)
        #expect(text("/a", filler + "# filler\n# filler\n" + entry) == .untrusted)
    }

    // MARK: config/read

    @Test func configReadNamesTheProjectsTable() {
        let result: JSONValue = ["config": ["model": "m", "projects": [
            "/work": ["trust_level": "trusted"], "/work/vendor": ["trust_level": "untrusted"], "/odd": ["trust_level": 1], "/bare": [:],
            "/text": "trusted", "relative": ["trust_level": "trusted"],
        ]], "origins": [:], "layers": .null]
        #expect(CodexTrust.level(cwd: "/work", configRead: result) == .trusted)
        #expect(CodexTrust.level(cwd: "/work/app", configRead: result) == .trusted)
        #expect(CodexTrust.level(cwd: "/work/vendor/lib", configRead: result) == .untrusted)
        #expect(CodexTrust.level(cwd: "/elsewhere", configRead: result) == .untrusted)
        for cwd in ["/odd", "/bare", "/text", "relative", "/relative", "", "/work/../work"] {
            #expect(CodexTrust.level(cwd: cwd, configRead: result) == .untrusted, "\(cwd)")
        }
    }

    @Test func aConfigReadWithoutProjectsTrustsNothingAndAnUnreadableOneSaysNothing() {
        for config: JSONValue in [["projects": .null], [:], ["projects": []], ["projects": "all"], ["projects": [:]]] {
            #expect(CodexTrust.level(cwd: "/work", configRead: ["config": config]) == .untrusted, "\(config)")
        }
        for result: JSONValue in [[:], .null, ["config": .null], ["config": "x"], ["projects": ["/work": ["trust_level": "trusted"]]], [1, 2]] {
            #expect(CodexTrust.level(cwd: "/work", configRead: result) == nil, "\(result)")
        }
    }

    @Test func twoSpellingsOfTheNearestFolderMustAgree() {
        let split = "[projects.\"/a\"]\ntrust_level = \"trusted\"\n[projects.\"/a/\"]\ntrust_level = \"untrusted\"\n"
        #expect(text("/a", split) == .untrusted)
        #expect(text("/a/b", split) == .untrusted)
        let agreed = "[projects.\"/a\"]\ntrust_level = \"trusted\"\n[projects.\"//a/\"]\ntrust_level = \"trusted\"\n"
        #expect(text("/a/b", agreed) == .trusted)
        let read: JSONValue = ["config": ["projects": ["/a": ["trust_level": "trusted"], "/a/": ["trust_level": "untrusted"]]]]
        #expect(CodexTrust.level(cwd: "/a", configRead: read) == .untrusted)
    }

    /// What a session loads a thread writable by: the folder's own entry, nothing wider.
    @Test func onlyTheFoldersOwnEntryRecordsItsTrust() {
        func recorded(_ cwd: String, _ projects: JSONValue) -> Bool {
            CodexTrust.recordsTrust(cwd: cwd, configRead: ["config": ["projects": projects]])
        }
        let projects: JSONValue = ["/work/app": ["trust_level": "trusted"], "/work/other": ["trust_level": "untrusted"], "/": ["trust_level": "trusted"]]
        #expect(recorded("/work/app", projects))
        #expect(recorded("/work/app/", projects))
        #expect(recorded("/", projects))
        // A parent's entry, a child's, a sibling's: not this folder's.
        for cwd in ["/work/app/sub", "/work", "/work/other", "/work/application", "/elsewhere", "", "work/app", "/work/app/../app", "/Work/App"] {
            #expect(!recorded(cwd, projects), "\(cwd)")
        }
        #expect(!recorded("/a", ["/a": ["trust_level": "trusted"], "/a/": ["trust_level": "untrusted"]]))
        #expect(!recorded("/a", ["/a": ["trust_level": "trusted"], "//a": [:]]))
        #expect(recorded("/a", ["/a": ["trust_level": "trusted"], "/a/": ["trust_level": "trusted"]]))
        for unreadable: JSONValue in [.null, [:], "all", [["/a"]], ["/a": "trusted"], ["/a": ["trust_level": true]], ["/a": ["trust_level": "Trusted"]]] {
            #expect(!recorded("/a", unreadable), "\(unreadable)")
        }
        #expect(!CodexTrust.recordsTrust(cwd: "/a", configRead: ["projects": ["/a": ["trust_level": "trusted"]]]))
        #expect(!CodexTrust.recordsTrust(cwd: "/a", configRead: .null))
    }

    @Test func aLongProjectsTableIsReadToItsEnd() {
        var projects: [String: JSONValue] = [:]
        for index in 0..<5_000 { projects["/other/\(index)"] = ["trust_level": "trusted"] }
        projects["/work"] = ["trust_level": "trusted"]
        #expect(CodexTrust.level(cwd: "/work/app", configRead: ["config": ["projects": .object(projects)]]) == .trusted)
        #expect(CodexTrust.level(cwd: "/others", configRead: ["config": ["projects": .object(projects)]]) == .untrusted)
    }
}
