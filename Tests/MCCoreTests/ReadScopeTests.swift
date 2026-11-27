import Foundation
import MCProtocol
import Testing
@testable import MCCore

/// F6: reads are allowed without asking only inside the project or under read-only toolchain
/// roots; secrets always escalate; anything that cannot be pinned down stays undecided.
@Suite struct ReadScopeTests {
    /// A project, a directory outside it, and a fake home holding secrets.
    struct Box {
        let base: URL
        var project: URL { base.appendingPathComponent("project") }
        var outside: URL { base.appendingPathComponent("outside") }
        var home: URL { base.appendingPathComponent("home") }

        init() throws {
            let tmp = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil)))
            base = tmp.appendingPathComponent("mccore-read-\(UUID().uuidString.prefix(8))")
            let fm = FileManager.default
            for dir in ["project/src", "outside", "home/.ssh", "home/.aws", "home/.gnupg", "home/Library/Keychains",
                        "home/Library/Application Support/MissionControl", "home/.cache/pip", "home/Library/Developer"] {
                try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try Data("x".utf8).write(to: project.appendingPathComponent("src/main.swift"))
            try Data("k".utf8).write(to: home.appendingPathComponent(".ssh/id_ed25519"))
            try Data("s".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        }

        var engine: RuleEngine { RuleEngine(home: home.path) }

        func tool(_ name: String, _ input: [String: JSONValue], cwd: URL? = nil) -> RuleOutcome {
            engine.evaluate(toolName: name, toolInput: .object(input), projectRoot: project, cwd: cwd ?? project)
        }

        func read(_ path: String) -> RuleOutcome {
            tool("Read", ["file_path": .string(path)])
        }

        func bash(_ command: String, cwd: URL? = nil) -> RuleOutcome {
            engine.evaluate(toolName: "Bash", toolInput: .object(["command": .string(command)]), projectRoot: project, cwd: cwd)
        }

        func link(_ relative: String, to target: URL) throws {
            try FileManager.default.createSymbolicLink(at: project.appendingPathComponent(relative), withDestinationURL: target)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    private let allowedTool = RuleOutcome.allow(rule: "read-only-tool")
    private let sensitive = RuleOutcome.escalate(reason: "read of sensitive path")

    // MARK: Tools

    @Test func toolsReadInsideTheProject() throws {
        let box = try Box()
        defer { box.remove() }
        #expect(box.read(box.project.path + "/src/main.swift") == allowedTool)
        #expect(box.read(box.project.path + "/src/new.swift") == allowedTool)
        #expect(box.tool("LS", ["path": .string(box.project.path)]) == allowedTool)
        #expect(box.tool("Grep", ["pattern": .string("x"), "path": .string(box.project.path + "/src")]) == allowedTool)
        #expect(box.tool("Grep", ["pattern": .string("/etc/passwd")]) == allowedTool)
        #expect(box.tool("Glob", ["pattern": .string("**/*.swift")]) == allowedTool)
        #expect(box.tool("Glob", ["pattern": .string(box.project.path + "/src/*.swift")]) == allowedTool)
        #expect(box.tool("TodoWrite", [:]) == allowedTool)
    }

    @Test func toolsReadUnderToolchainRoots() throws {
        let box = try Box()
        defer { box.remove() }
        for path in ["/usr/include/stdio.h", "/bin/ls", "/System/Library/Frameworks", "/Library/Developer/x",
                     "/Applications/Xcode.app/Contents/Developer", "/Applications/Xcode-beta.app/x", "/opt/homebrew/include/x.h",
                     box.home.path + "/Library/Developer/Xcode", box.home.path + "/.swiftpm/cache", box.home.path + "/.cargo/registry/src",
                     box.home.path + "/.npm/_cacache", box.home.path + "/.cache/pip"] {
            #expect(box.read(path) == allowedTool, "\(path)")
        }
        #expect(box.tool("Glob", ["pattern": .string("/usr/include/**/*.h")]) == allowedTool)
    }

    @Test func toolsOutsideAreUndecided() throws {
        let box = try Box()
        defer { box.remove() }
        for path in ["/etc/hosts", box.outside.path + "/secret.txt", box.home.path + "/notes.txt", "/Applications/Safari.app/x",
                     "/System/Volumes/Data" + box.home.path + "/.ssh/id_ed25519", "/", box.project.path + "/../outside/secret.txt",
                     "~/notes.txt", "/Users"] {
            #expect(box.read(path) == .undecided, "\(path)")
        }
        #expect(box.tool("Read", ["file_path": .number(1)]) == .undecided)
        #expect(box.tool("Read", [:]) == .undecided)
        #expect(box.tool("LS", ["path": .string("/private/etc")]) == .undecided)
        #expect(box.tool("Grep", ["pattern": .string("x"), "path": .string(box.outside.path)]) == .undecided)
        #expect(box.tool("Glob", ["pattern": .string("/etc/*")]) == .undecided)
        #expect(box.tool("Glob", ["pattern": .string("../outside/*")]) == .undecided)
        #expect(box.tool("Glob", ["pattern": .string("src/../../outside/*")]) == .undecided)
        #expect(box.tool("Glob", ["pattern": .string("~/*")]) == .undecided)
        #expect(box.tool("Glob", ["pattern": .number(3)]) == .undecided)
        // Without a path, the cwd is read: it must be inside the project.
        #expect(box.tool("Grep", ["pattern": .string("x")], cwd: box.outside) == .undecided)
        #expect(box.tool("Glob", ["pattern": .string("*")], cwd: URL(fileURLWithPath: "/usr")) == .undecided)
        #expect(box.engine.evaluate(toolName: "LS", toolInput: .object([:]), projectRoot: box.project, cwd: nil) == .undecided)
        // A relative path is read from the cwd; without one it cannot be placed.
        #expect(box.read("src/main.swift") == allowedTool)
        #expect(box.tool("Read", ["file_path": .string("src/main.swift")], cwd: box.outside) == .undecided)
        let noCwd = box.engine.evaluate(
            toolName: "Read", toolInput: .object(["file_path": .string("src/main.swift")]), projectRoot: box.project, cwd: nil)
        #expect(noCwd == .undecided)
        #expect(box.engine.evaluate(toolName: "Read", toolInput: .null, projectRoot: URL(string: "https://x")!, cwd: nil) == .undecided)
    }

    @Test func secretsAlwaysEscalate() throws {
        let box = try Box()
        defer { box.remove() }
        for path in [".ssh/id_ed25519", ".aws/credentials", ".gnupg/pubring.kbx", "Library/Keychains/login.keychain-db",
                     "Library/Application Support/MissionControl/config.json", ".SSH/id_ed25519", ".ssh"] {
            #expect(box.read(box.home.path + "/" + path) == sensitive, "\(path)")
        }
        #expect(box.tool("Grep", ["pattern": .string("BEGIN"), "path": .string(box.home.path + "/.ssh")]) == sensitive)
        #expect(box.tool("Glob", ["pattern": .string(box.home.path + "/.aws/*")]) == sensitive)
        #expect(box.tool("LS", ["path": .string(box.home.path + "/.gnupg")]) == sensitive)
    }

    @Test func symlinksAreResolved() throws {
        let box = try Box()
        defer { box.remove() }
        try box.link("keys", to: box.home.appendingPathComponent(".ssh"))
        try box.link("out", to: box.outside)
        try box.link("inc", to: URL(fileURLWithPath: "/usr/include"))
        #expect(box.read(box.project.path + "/keys/id_ed25519") == sensitive)
        #expect(box.read(box.project.path + "/out/secret.txt") == .undecided)
        #expect(box.read(box.project.path + "/inc/stdio.h") == allowedTool)
        #expect(box.bash("cat keys/id_ed25519", cwd: box.project) == sensitive)
        #expect(box.bash("cat out/secret.txt", cwd: box.project) == .undecided)
        #expect(box.bash("cat inc/stdio.h", cwd: box.project) == .allow(rule: "cat"))
    }

    // MARK: Shell

    @Test func readCommandsInsideTheProjectAreAllowed() throws {
        let box = try Box()
        defer { box.remove() }
        for (command, rule) in [
            ("cat src/main.swift", "cat"), ("ls", "ls"), ("ls -la src", "ls"), ("head -n 5 src/main.swift", "head"),
            ("tail -20 src/main.swift", "tail"), ("wc -l src/main.swift " + box.project.path + "/src/main.swift", "wc"),
            ("grep -rn needle .", "grep"), ("rg foo", "rg"), ("rg -n foo src", "rg"), ("find . -name '*.swift'", "find"),
            ("cat /usr/include/stdio.h", "cat"), ("ls /opt/homebrew/bin", "ls"), ("pwd && echo done", "pwd"),
            ("cat src/main.swift | head -n 2", "cat"), ("rg -- -foo .", "rg"),
        ] {
            #expect(box.bash(command, cwd: box.project) == .allow(rule: rule), "\(command)")
        }
        #expect(box.bash("ls", cwd: box.project.appendingPathComponent("src")) == .allow(rule: "ls"))
    }

    @Test func readCommandsOutsideAreUndecided() throws {
        let box = try Box()
        defer { box.remove() }
        for command in [
            "cat /etc/hosts", "cat ../outside/secret.txt", "cat src/../../outside/secret.txt", "ls /", "ls ~",
            "cat ~/notes", "head " + box.outside.path + "/secret.txt", "grep -r x " + box.outside.path,
            "find / -name x", "find . -newer /etc/hosts", "rg -L foo", "rg --follow foo", "grep -R foo .",
            "grep --dereference-recursive foo .", "find -L .", "find . -follow", "ls -RL", "grep --file=/etc/hosts x",
            "grep -f/etc/hosts x", "cat *.swift", "cat $HOME/x", "wc -l ~/x",
        ] {
            #expect(box.bash(command, cwd: box.project) == .undecided, "\(command)")
        }
        // A command whose target is the cwd needs the cwd inside the project.
        #expect(box.bash("ls", cwd: box.outside) == .undecided)
        #expect(box.bash("rg -e foo", cwd: box.outside) == .undecided)
        #expect(box.bash("ls", cwd: nil) == .undecided)
        #expect(box.bash("cat src/main.swift", cwd: nil) == .undecided)
        #expect(box.bash("cat src/main.swift", cwd: box.outside) == .undecided)
        // Absolute operands under a toolchain root work from anywhere the cwd can be resolved.
        #expect(box.bash("cat /usr/include/stdio.h", cwd: box.outside) == .allow(rule: "cat"))
        #expect(box.bash("cat /usr/include/stdio.h", cwd: nil) == .allow(rule: "cat"))
    }

    @Test func readCommandsOnSecretsEscalate() throws {
        let box = try Box()
        defer { box.remove() }
        for command in [
            "cat ~/.ssh/id_ed25519", "cat " + box.home.path + "/.aws/credentials", "ls ~/.gnupg", "head ~/.ssh/*",
            "grep -r BEGIN ~/.ssh", "cat \"$X\" ~/.ssh/id_ed25519", "rg --files ~/Library/Keychains",
            "find ~/.ssh -type f", "tail '" + box.home.path + "/Library/Application Support/MissionControl/config.json'",
            "cat src/main.swift > /dev/null; cat ~/.ssh/config", "grep --file=~/.ssh/id_ed25519 x",
        ] {
            #expect(box.bash(command, cwd: box.project) == sensitive, "\(command)")
        }
        // Other commands are judged by their own rules.
        #expect(box.bash("echo ~/.ssh/id_ed25519", cwd: box.project) == .allow(rule: "echo"))
    }

    @Test func edgeCases() throws {
        let box = try Box()
        defer { box.remove() }
        // The cwd itself inside a secret directory.
        #expect(box.bash("ls", cwd: box.home.appendingPathComponent(".ssh")) == sensitive)
        // A path that is not a string.
        #expect(box.tool("Grep", ["pattern": .string("x"), "path": .number(1)]) == .undecided)
        // A home that cannot be resolved protects nothing extra but breaks nothing.
        let odd = RuleEngine(home: "relative/home")
        let outcome = odd.evaluate(toolName: "Read", toolInput: .object(["file_path": .string("/usr/include/x.h")]), projectRoot: box.project)
        #expect(outcome == allowedTool)
    }

    @Test func theDefaultHomeIsTheUsers() {
        #expect(RuleEngine().home == FileManager.default.homeDirectoryForCurrentUser.path)
    }
}
