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

    private static func table(_ projects: [String: String]) -> JSONValue {
        .object(projects.mapValues { ["trust_level": .string($0)] })
    }

    /// A `config/read` result: the merged table, and one layer per (type, table).
    private static func read(merged: [String: String], layers: [(String, [String: String])]) -> JSONValue {
        [
            "config": ["projects": table(merged)],
            "layers": .array(layers.map { ["name": ["type": .string($0.0)], "config": ["projects": table($0.1)], "disabledReason": .null] }),
        ]
    }

    /// What a session loads a thread writable by: the folder's own entry in the user's own config.
    @Test func onlyTheUsersOwnEntryForTheFolderItselfRecordsItsTrust() {
        func recorded(_ cwd: String, _ projects: [String: String]) -> Bool {
            CodexTrust.recordsTrust(cwd: cwd, configRead: Self.read(merged: projects, layers: [("user", projects)]))
        }
        let projects = ["/work/app": "trusted", "/work/other": "untrusted", "/": "trusted"]
        #expect(recorded("/work/app", projects))
        #expect(recorded("/", projects))
        // A parent's entry, a child's, a sibling's, another spelling of the folder: not this folder's.
        for cwd in ["/work/app/sub", "/work", "/work/other", "/work/application", "/elsewhere", "", "work/app", "/work/app/../app", "/Work/App", "/work/app/", "//work/app"] {
            #expect(!recorded(cwd, projects), "\(cwd)")
        }
        // The key must be the folder byte for byte; another spelling counts for nothing but can veto.
        #expect(!recorded("/a", ["/a/": "trusted"]))
        #expect(!recorded("/a", ["/a": "trusted", "/a/": "untrusted"]))
        #expect(!recorded("/a", ["/a": "trusted", "//a": "Trusted"]))
        #expect(recorded("/a", ["/a": "trusted", "/a/": "trusted"]))
        #expect(!recorded("/a", ["/a": "Trusted"]))
    }

    @Test func aRepositoryCannotDeclareItselfTrusted() {
        let own = ["/a": "trusted"]
        func recorded(merged: [String: String] = own, _ layers: [(String, [String: String])]) -> Bool {
            CodexTrust.recordsTrust(cwd: "/a", configRead: Self.read(merged: merged, layers: layers))
        }
        #expect(recorded([("user", own)]))
        #expect(recorded([("system", [:]), ("user", own), ("project", own)]))
        // Every layer that is not the user's own config file.
        for layer in ["project", "sessionFlags", "system", "mdm", "enterpriseManaged", "packagedDefaults", "legacyManagedConfigTomlFromFile", "User", ""] {
            #expect(!recorded([(layer, own)]), "\(layer)")
        }
        #expect(!recorded([]))
        #expect(!recorded([("user", [:]), ("project", own)]))
        #expect(!recorded([("user", ["/a": "untrusted"]), ("project", own)]))
        // The user's layer says so, but what is in force does not, or another spelling there disagrees.
        #expect(!recorded(merged: ["/a": "untrusted"], [("user", own)]))
        #expect(!recorded(merged: [:], [("user", own)]))
        #expect(!recorded(merged: ["/a": "trusted", "/a/": "untrusted"], [("user", own)]))
        #expect(!recorded([("user", ["/a": "trusted", "/a/": "untrusted"])]))
        // Two user layers: one that records the trust is enough, unless the other disagrees.
        #expect(recorded([("user", [:]), ("user", own)]))
        #expect(!recorded([("user", ["/a/": "untrusted"]), ("user", own)]))
    }

    @Test func aConfigReadWithoutReadableLayersRecordsNothing() {
        let table: JSONValue = ["/a": ["trust_level": "trusted"]]
        let layer: JSONValue = ["name": ["type": "user"], "config": ["projects": table], "disabledReason": .null]
        #expect(CodexTrust.recordsTrust(cwd: "/a", configRead: ["config": ["projects": table], "layers": [layer]]))
        let unreadable: [JSONValue] = [
            ["config": ["projects": table]], ["config": ["projects": table], "layers": .null], ["config": ["projects": table], "layers": "user"],
            ["layers": [layer]], ["config": ["projects": .null], "layers": [layer]], .null, [:],
            ["config": ["projects": table], "layers": [["name": "user", "config": ["projects": table]]]],
            ["config": ["projects": table], "layers": [["name": ["type": "user"], "config": ["projects": "all"]]]],
            ["config": ["projects": table], "layers": [["name": ["type": "user"], "config": ["projects": table], "disabledReason": "untrusted"]]],
            ["config": ["projects": table], "layers": [["name": ["type": "user"], "config": ["projects": ["/a": "trusted"]]]]],
            ["config": ["projects": table], "layers": [["name": ["type": "user"], "config": ["projects": ["/a": ["trust_level": true]]]]]],
        ]
        for result in unreadable { #expect(!CodexTrust.recordsTrust(cwd: "/a", configRead: result), "\(result)") }
    }

    @Test func aLongProjectsTableIsReadToItsEnd() {
        var projects: [String: JSONValue] = [:]
        for index in 0..<5_000 { projects["/other/\(index)"] = ["trust_level": "trusted"] }
        projects["/work"] = ["trust_level": "trusted"]
        #expect(CodexTrust.level(cwd: "/work/app", configRead: ["config": ["projects": .object(projects)]]) == .trusted)
        #expect(CodexTrust.level(cwd: "/others", configRead: ["config": ["projects": .object(projects)]]) == .untrusted)
    }
}
