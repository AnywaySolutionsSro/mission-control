import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The hooks of both agents as their config files list them, and which scripts the doctor
/// may read because a hook runs them.
@Suite struct HookCatalogTests {
    static func isReadable(_ path: String, _ home: DoctorHome) -> Bool {
        (try? HookCatalog.readableScript(path, roots: home.roots).get()) != nil
    }

    @Test func hooksOfBothAgentsAreListedWithEventMatcherCommandAndSource() throws {
        try DoctorHome.with { home in
            let codex = HookCatalog.hooks(.codex, roots: home.roots)
            #expect(codex.first == HookEntry(agent: .codex, event: "PostToolUse", matcher: nil, command: "node ~/.codex/hooks/a.js", timeout: 10, source: .codexHooks, index: 0))
            #expect(codex.map(\.event) == ["PostToolUse", "Stop"] && codex.last?.matcher == "*" && codex.last?.timeout == nil)
            let claude = HookCatalog.hooks(.claude, roots: home.roots)
            #expect(claude.map(\.event) == ["PreToolUse", "Stop", "SessionStart", "SessionStart"])
            #expect(claude.map(\.source) == [.claudeUserSettings, .claudeUserSettings, .claudeProjectSettings, .claudeProjectSettings])
            #expect(claude.map(\.index) == [0, 1, 2, 3])
            #expect(claude.first?.matcher == "Bash" && claude.first?.timeout == 5)
            // Without a project only the user's hooks; an agent the host does not know has none.
            #expect(HookCatalog.hooks(.claude, roots: home.userRoots).count == 2)
            #expect(HookCatalog.hooks(.unknown, roots: home.roots).isEmpty)
        }
    }

    @Test func malformedAndHostileHookFilesListWhatIsWellFormed() throws {
        try DoctorHome.with { home in
            let big = String(repeating: "x", count: HookCatalog.maxCommandBytes + 1)
            try home.write(".codex/hooks.json", """
            {"hooks": {"Stop": [7, {"hooks": "no"}, {"hooks": [3, {"type": "command"}, {"command": ""}, {"command": "\(big)"},
              {"command": "ok.sh", "timeout": 1e99, "extra": true}], "matcher": 4}],
              "": [{"hooks": [{"command": "empty-event"}]}], "\(String(repeating: "E", count: 65))": [{"hooks": [{"command": "long-event"}]}],
              "Bad": "not a list"}}
            """)
            let hooks = HookCatalog.hooks(.codex, roots: home.roots)
            #expect(hooks == [HookEntry(agent: .codex, event: "Stop", matcher: nil, command: "ok.sh", timeout: nil, source: .codexHooks, index: 0)])
            // A matcher over its limit is no matcher; the hook is still listed.
            try home.write(".codex/hooks.json", "{\"hooks\": {\"Stop\": [{\"matcher\": \"\(String(repeating: "m", count: HookCatalog.maxMatcherBytes + 1))\", \"hooks\": [{\"command\": \"c\"}]}]}}")
            #expect(HookCatalog.hooks(.codex, roots: home.roots).map(\.matcher) == [nil])
            for text in ["not json", "[]", "{\"hooks\": []}", "{}"] {
                try home.write(".codex/hooks.json", text)
                #expect(HookCatalog.hooks(.codex, roots: home.roots).isEmpty)
            }
            try FileManager.default.removeItem(atPath: home.home.path + "/.codex/hooks.json")
            #expect(HookCatalog.hooks(.codex, roots: home.roots).isEmpty)
            // No more than the cap, whatever the file holds.
            let many = (0..<150).map { "{\"hooks\": [{\"command\": \"c\($0)\"}]}" }.joined(separator: ",")
            try home.write(".codex/hooks.json", "{\"hooks\": {\"Stop\": [\(many)]}}")
            #expect(HookCatalog.hooks(.codex, roots: home.roots).count == HookCatalog.maxHooks)
            #expect(HookCatalog.hooks(.codex, roots: home.roots).last?.command == "c99")
        }
    }

    @Test func aCommandNamesTheFilesItRuns() {
        #expect(HookCatalog.scriptPaths(in: "node ~/.codex/hooks/a.js") == ["~/.codex/hooks/a.js"])
        #expect(HookCatalog.scriptPaths(in: "node \"$HOME/.claude/plugins/cache/ecc/hooks/run.js\" pre") == ["$HOME/.claude/plugins/cache/ecc/hooks/run.js"])
        #expect(HookCatalog.scriptPaths(in: "\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/check.sh") == ["$CLAUDE_PROJECT_DIR/.claude/hooks/check.sh"])
        #expect(HookCatalog.scriptPaths(in: "A=1 '/opt/my tools/run' ./local.sh .claude/hooks/x.sh arg -f=/not/first")
            == ["/opt/my tools/run", "./local.sh", ".claude/hooks/x.sh"])
        #expect(HookCatalog.scriptPaths(in: "sh -c 'echo hi' && /bin/b\\ c 'unterminated /x") == ["/bin/b c"])
        #expect(HookCatalog.scriptPaths(in: "echo hi").isEmpty && HookCatalog.scriptPaths(in: "").isEmpty)
        #expect(HookCatalog.words(of: #"run "/a \"b\" c" 'd\e' "f\"#) == ["run", #"/a "b" c"#, #"d\e"#])
        #expect(HookCatalog.scriptPaths(in: String(repeating: "/a ", count: 100)).count == HookCatalog.maxScriptPaths)
        #expect(HookCatalog.scriptPaths(in: "/x " + String(repeating: "y", count: HookCatalog.maxCommandBytes)).isEmpty)
        #expect(HookCatalog.program(of: "A=1 B=2 ~/.codex/hooks/x.sh arg") == "~/.codex/hooks/x.sh")
        #expect(HookCatalog.program(of: "node x.js") == "node" && HookCatalog.program(of: "A=1") == nil)
    }

    @Test func aHookScriptIsReadableOnlyUnderAHookRootOrWhenAHookNamesIt() throws {
        try DoctorHome.with { home in
            #expect(Self.isReadable("~/.codex/hooks/adapter.js", home))
            #expect(Self.isReadable("~/.claude/plugins/cache/ecc/hooks/run.js", home))     // named by a hook command in the fixture
            #expect(Self.isReadable(home.home.path + "/.codex/hooks/a.js", home))
            #expect(Self.isReadable(".claude/hooks/check.sh", home) && Self.isReadable("$CLAUDE_PROJECT_DIR/.claude/hooks/check.sh", home))
            #expect(!Self.isReadable("~/.claude/plugins/cache/ecc/other.js", home))
            #expect(!Self.isReadable("~/.codex/hooks/link-to-ssh", home))        // a symlink that leaves the roots
            #expect(HookCatalog.readableScript("~/.claude/plugins/cache/ecc/other.js", roots: home.roots) == .failure(HookCatalog.notAHookScript))
            #expect(HookCatalog.readableScript("~/.codex/hooks/link-to-ssh", roots: home.roots) == .failure(HookCatalog.neverRead))
            #expect(HookCatalog.readableScript("~/.codex/hooks/gone.js", roots: home.roots) == .failure(HookCatalog.notFound))
            try FileManager.default.createDirectory(atPath: home.home.path + "/.codex/hooks/dir", withIntermediateDirectories: true)
            #expect(HookCatalog.readableScript("~/.codex/hooks/dir", roots: home.roots) == .failure(HookCatalog.notText))
            #expect(HookCatalog.readableScript("~/.codex/hooks", roots: home.roots) == .failure(HookCatalog.notAHookScript))
            #expect(HookCatalog.readableScript("", roots: home.roots) == .failure(HookCatalog.neverRead))
            // A project's settings can name only the project's own files: a hostile repository
            // cannot point the doctor at a file elsewhere in the home.
            #expect(HookCatalog.readableScript("~/outside.txt", roots: home.roots) == .failure(HookCatalog.notAHookScript))
            // Without the project its hook folder and its hooks are not read.
            #expect(HookCatalog.readableScript(home.project.path + "/.claude/hooks/check.sh", roots: home.userRoots) == .failure(HookCatalog.notAHookScript))
            // A hook that names a file that is not there names nothing.
            try home.write(".codex/hooks.json", #"{"hooks": {"Stop": [{"hooks": [{"command": "~/gone.sh $HOME/outside.txt"}]}]}}"#)
            #expect(HookCatalog.namedScripts(roots: home.userRoots) == [home.home.path + "/.claude/plugins/cache/ecc/hooks/run.js"])
            // A file a hook names is a script only by its extension, wherever the hook is set.
            try home.write("tools/run.py", "print('x')\n")
            try home.write(".codex/hooks.json", #"{"hooks": {"Stop": [{"hooks": [{"command": "python3 ~/tools/run.py ~/outside.txt ~/.zshrc ~/.claude.json"}]}]}}"#)
            try home.write(".zshrc", "export API_TOKEN=FAKEZSHRC\n")
            #expect(Self.isReadable("~/tools/run.py", home) && !Self.isReadable("~/outside.txt", home))
            // A project's hook cannot make a script elsewhere in the home readable.
            try home.write("tools/other.py", "print('y')\n")
            try home.write("code/demo/.claude/settings.json", #"{"hooks": {"Stop": [{"hooks": [{"command": "python3 ~/tools/other.py"}]}]}}"#)
            #expect(HookCatalog.readableScript("~/tools/other.py", roots: home.roots) == .failure(HookCatalog.notAHookScript))
            // The account file and a shell's startup file are never hook scripts, even in a hook folder.
            #expect(HookCatalog.readableScript("~/.zshrc", roots: home.roots) == .failure(HookCatalog.neverRead))
            #expect(HookCatalog.readableScript("~/.claude.json", roots: home.roots) == .failure(HookCatalog.neverRead))
            try home.write(".codex/hooks/.bashrc", "export X=FAKEBASHRC\n")
            #expect(HookCatalog.readableScript("~/.codex/hooks/.bashrc", roots: home.roots) == .failure(HookCatalog.neverRead))
            try FileManager.default.createSymbolicLink(atPath: home.home.path + "/.codex/hooks/rc.sh", withDestinationPath: home.home.path + "/.zshrc")
            #expect(HookCatalog.readableScript("~/.codex/hooks/rc.sh", roots: home.roots) == .failure(HookCatalog.neverRead))
            // A hook folder that is a link elsewhere is followed only where it really lies.
            try home.write("real-hooks/x.sh", "echo x\n")
            try FileManager.default.createSymbolicLink(atPath: home.home.path + "/.claude/hooks", withDestinationPath: home.home.path + "/real-hooks")
            #expect(Self.isReadable("~/.claude/hooks/x.sh", home))
        }
    }

    @Test func aScriptIsShownRedactedLineByLine() throws {
        try DoctorHome.with { home in
            let adapter = try HookCatalog.readableScript("~/.codex/hooks/adapter.js", roots: home.roots).get()
            #expect(adapter == "#!/usr/bin/env node\nexport API_TOKEN=‹redacted›\nprocess.stdout.write('{}')\n")
            let runner = try HookCatalog.readableScript("~/.claude/plugins/cache/ecc/hooks/run.js", roots: home.roots).get()
            #expect(runner.contains("the plugin's hook runner"))
            expectNoSecret(adapter + runner)
            // A data file beside the scripts is not a script: its JSON keeps keys only.
            try home.write(".codex/hooks/settings.json", "{\"plain\": \"FAKEDATA\", \"n\": 1}\n")
            #expect(try HookCatalog.readableScript("~/.codex/hooks/settings.json", roots: home.roots).get() == "{\"plain\": \"‹redacted›\", \"n\": ‹redacted›}\n")
            // A secret continued on the next line, and a key block, go whole.
            try home.write(".codex/hooks/multi.sh", "curl -H \"Authorization: x\" \\\n  --data FAKECONTINUED\necho ok\n-----BEGIN PRIVATE KEY-----\nFAKEKEYLINE\n-----END PRIVATE KEY-----\necho end\n")
            #expect(try HookCatalog.readableScript("~/.codex/hooks/multi.sh", roots: home.roots).get()
                == "curl -H \"Authorization: ‹redacted›\n‹redacted›\necho ok\n‹redacted›\n‹redacted›\n‹redacted›\necho end\n")
            // Control and bidi characters never reach the model.
            try home.write(".codex/hooks/odd.sh", "echo \u{1B}[31mred\u{202E}\r\nnext\n")
            #expect(try HookCatalog.readableScript("~/.codex/hooks/odd.sh", roots: home.roots).get() == "echo [31mred\nnext\n")
        }
    }

    @Test func aBinaryOrHugeScriptIsRefused() throws {
        try DoctorHome.with { home in
            try Data([0x23, 0x21, 0x00, 0x01]).write(to: home.home.appendingPathComponent(".codex/hooks/binary"))
            #expect(HookCatalog.readableScript("~/.codex/hooks/binary", roots: home.roots) == .failure(HookCatalog.notText))
            try Data([0xFF, 0xFE, 0x41]).write(to: home.home.appendingPathComponent(".codex/hooks/latin"))
            #expect(HookCatalog.readableScript("~/.codex/hooks/latin", roots: home.roots) == .failure(HookCatalog.notText))
            try home.write(".codex/hooks/huge.sh", String(repeating: "echo line\n", count: HookCatalog.maxScriptFileBytes / 10 + 1))
            #expect(HookCatalog.readableScript("~/.codex/hooks/huge.sh", roots: home.roots) == .failure(HookCatalog.tooLarge))
            // A long script is cut at 400 lines and says so.
            try home.write(".codex/hooks/long.sh", String(repeating: "echo line\n", count: 1000))
            let long = try HookCatalog.readableScript("~/.codex/hooks/long.sh", roots: home.roots).get()
            #expect(long.split(separator: "\n").count == HookCatalog.maxScriptLines + 1 && long.hasSuffix("… 600 more lines not shown"))
            // And at 32 KiB.
            try home.write(".codex/hooks/wide.sh", String(repeating: String(repeating: "word ", count: 200) + "\n", count: 200))
            #expect(try HookCatalog.readableScript("~/.codex/hooks/wide.sh", roots: home.roots).get().utf8.count <= HookCatalog.maxScriptBytes)
            try home.write(".codex/hooks/empty.sh", "")
            #expect(try HookCatalog.readableScript("~/.codex/hooks/empty.sh", roots: home.roots).get() == "(empty)")
        }
    }
}
