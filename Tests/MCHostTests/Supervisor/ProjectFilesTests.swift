import Foundation
import MCProtocol
import Testing
@testable import MCHost

private func ok(_ result: Result<String, ProjectFiles.Failure>) -> String? {
    try? result.get()
}

private func withProject(_ body: (TempProject, ProjectFiles) throws -> Void) throws {
    let project = try TempProject()
    defer { project.cleanup() }
    let files = try #require(ProjectFiles(root: project.root))
    try body(project, files)
}

private func withProject(_ body: (TempProject, ProjectFiles) async throws -> Void) async throws {
    let project = try TempProject()
    defer { project.cleanup() }
    let files = try #require(ProjectFiles(root: project.root))
    try await body(project, files)
}

@Suite struct ProjectFilesTests {
    @Test func unresolvableRoot() {
        #expect(ProjectFiles(root: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")) == nil)
    }

    @Test func readsNumberedLines() throws {
        try withProject { _, files in
            #expect(ok(files.readFile("src/main.swift", offset: nil, limit: nil))
                == "     1\tlet answer = 42\n     2\tprint(answer)\n     3\t")
            #expect(ok(files.readFile("src/main.swift", offset: 2, limit: 1)) == "     2\tprint(answer)")
            #expect(ok(files.readFile("src/main.swift", offset: 9, limit: nil)) == "(no lines at offset 9; the file has 3)")
            #expect(files.readFile("README.md", offset: 0, limit: nil) == .failure(.invalid("offset and limit must be positive")))
            #expect(files.readFile("README.md", offset: 1, limit: 0) == .failure(.invalid("offset and limit must be positive")))
            // An absolute path inside the root works too.
            #expect(ok(files.readFile(files.root + "/README.md", offset: 1, limit: 1)) == "     1\t# Demo")
        }
    }

    @Test func readIsBounded() throws {
        try withProject { project, files in
            try project.write("big.txt", (1...1000).map { "line \($0) " + String(repeating: "x", count: 100) }.joined(separator: "\n"))
            let text = ok(files.readFile("big.txt", offset: nil, limit: 5000)) ?? ""
            #expect(text.utf8.count <= ProjectFiles.maxReadBytes)
            #expect(text.hasSuffix("…"))
        }
    }

    @Test func refusesEscapesAndSecrets() throws {
        try withProject { project, files in
            let outside = project.base.appendingPathComponent("outside.txt")
            try Data("secret".utf8).write(to: outside)
            try FileManager.default.createSymbolicLink(atPath: project.root.path + "/link", withDestinationPath: outside.path)
            try FileManager.default.createSymbolicLink(atPath: project.root.path + "/innerlink", withDestinationPath: "README.md")
            try project.write(".env", "TOKEN=1")
            try project.write("config/prod.pem", "key")
            try project.write(".git/config", "[remote]")
            try FileManager.default.createSymbolicLink(atPath: project.root.path + "/innocent", withDestinationPath: ".env")
            #expect(files.readFile("../outside.txt", offset: nil, limit: nil) == .failure(.outside))
            #expect(files.readFile(outside.path, offset: nil, limit: nil) == .failure(.outside))
            #expect(files.readFile("link", offset: nil, limit: nil) == .failure(.outside))
            #expect(files.readFile("/etc/hosts", offset: nil, limit: nil) == .failure(.outside))
            #expect(files.readFile(".env", offset: nil, limit: nil) == .failure(.sensitive))
            #expect(files.readFile("config/prod.pem", offset: nil, limit: nil) == .failure(.sensitive))
            #expect(files.readFile(".git/config", offset: nil, limit: nil) == .failure(.sensitive))
            #expect(files.readFile("innocent", offset: nil, limit: nil) == .failure(.sensitive))
            #expect(files.readFile("~/x", offset: nil, limit: nil) == .failure(.invalid("bad path")))
            #expect(files.readFile("", offset: nil, limit: nil) == .failure(.invalid("bad path")))
            #expect(files.readFile("a\u{0}b", offset: nil, limit: nil) == .failure(.invalid("bad path")))
            #expect(files.readFile("missing.txt", offset: nil, limit: nil) == .failure(.notFound))
            #expect(files.readFile("src", offset: nil, limit: nil) == .failure(.notAFile))
            // A symlink that stays inside resolves to its target.
            #expect(ok(files.readFile("innerlink", offset: 1, limit: 1)) == "     1\t# Demo")
        }
    }

    @Test func rootNameNeverCountsAsSensitive() throws {
        let project = try TempProject(name: "secret-santa")
        defer { project.cleanup() }
        let files = try #require(ProjectFiles(root: project.root))
        #expect(ok(files.readFile("README.md", offset: 1, limit: 1)) == "     1\t# Demo")
        #expect(ok(files.readFile(files.root + "/README.md", offset: 1, limit: 1)) == "     1\t# Demo")
    }

    @Test func refusesBinaryAndSpecialFiles() throws {
        try withProject { project, files in
            try Data([0x41, 0x00, 0x42]).write(to: project.root.appendingPathComponent("blob.bin"))
            #expect(files.readFile("blob.bin", offset: nil, limit: nil) == .failure(.binary))
            let fifo = project.root.path + "/pipe"
            #expect(mkfifo(fifo, 0o600) == 0)
            #expect(files.readFile("pipe", offset: nil, limit: nil) == .failure(.notAFile))
            let locked = project.root.appendingPathComponent("locked.txt")
            try Data("x".utf8).write(to: locked)
            chmod(locked.path, 0)
            #expect(files.readFile("locked.txt", offset: nil, limit: nil) == .failure(.notFound))
            chmod(locked.path, 0o600)
        }
    }

    @Test func listsDirectories() throws {
        try withProject { project, files in
            try project.write(".env.local", "x")
            try FileManager.default.createSymbolicLink(atPath: project.root.path + "/ln", withDestinationPath: "README.md")
            #expect(ok(files.listDirectory(".")) == "README.md\nln@\nsrc/")
            try FileManager.default.createDirectory(at: project.root.appendingPathComponent("empty"), withIntermediateDirectories: true)
            #expect(ok(files.listDirectory("empty")) == "(empty)")
            #expect(files.listDirectory("README.md") == .failure(.notADirectory))
            #expect(files.listDirectory("../") == .failure(.outside))
            for index in 0..<(ProjectFiles.maxEntries + 2) {
                try project.write("many/f\(String(format: "%04d", index))", "")
            }
            let many = (ok(files.listDirectory("many")) ?? "").split(separator: "\n")
            #expect(many.count == ProjectFiles.maxEntries + 1)
            #expect(many.last == "… 2 more")
        }
    }

    @Test func searchesLiterally() throws {
        try withProject { project, files in
            try project.write("src/util.swift", "func answer() {}\n// ANSWER (.*)+\n")
            try project.write("node_modules/dep/index.js", "answer")
            try project.write(".env", "ANSWER=1")
            try Data([0x61, 0x6E, 0x73, 0x77, 0x65, 0x72, 0x00]).write(to: project.root.appendingPathComponent("bin.dat"))
            try FileManager.default.createSymbolicLink(atPath: project.root.path + "/ln.swift", withDestinationPath: "src/util.swift")
            let result = ok(files.search("answer", in: nil))
            #expect(result == "src/main.swift:1: let answer = 42\nsrc/main.swift:2: print(answer)\nsrc/util.swift:1: func answer() {}\nsrc/util.swift:2: // ANSWER (.*)+")
            #expect(ok(files.search("(.*)+", in: "src")) == "src/util.swift:2: // ANSWER (.*)+")
            #expect(ok(files.search("print", in: "src/main.swift")) == "src/main.swift:2: print(answer)")
            #expect(ok(files.search("nothing-like-this", in: nil)) == "(no matches)")
            #expect(files.search("", in: nil) == .failure(.invalid("pattern must be one line of 1 to 200 characters")))
            #expect(files.search("a\nb", in: nil) == .failure(.invalid("pattern must be one line of 1 to 200 characters")))
            #expect(files.search(String(repeating: "a", count: 201), in: nil) == .failure(.invalid("pattern must be one line of 1 to 200 characters")))
            #expect(files.search("x", in: "../") == .failure(.outside))
        }
    }

    @Test func emptyFilesAndUnreadableDirectories() throws {
        try withProject { project, files in
            try project.write("empty.txt", "")
            #expect(ok(files.readFile("empty.txt", offset: nil, limit: nil)) == "     1\t")
            try project.write("locked/inside.txt", "answer")
            let locked = project.root.appendingPathComponent("locked").path
            chmod(locked, 0)
            defer { chmod(locked, 0o700) }
            #expect(ok(files.search("answer", in: nil)) == "src/main.swift:1: let answer = 42\nsrc/main.swift:2: print(answer)")
        }
    }

    @Test func searchStopsAtMaxMatches() throws {
        try withProject { project, files in
            try project.write("a.txt", String(repeating: "hit\n", count: 60))
            try project.write("b.txt", "hit\n")
            let lines = (ok(files.search("hit", in: nil)) ?? "").split(separator: "\n")
            #expect(lines.count == ProjectFiles.maxMatches)
            #expect(!lines.contains { $0.hasPrefix("b.txt") })
        }
    }

    @Test func sensitiveNames() {
        for name in [".ENV", ".env.production", "id_rsa.pub", "server.KEY", "Credentials.json", "secrets.yaml", ".git", "terraform.tfstate"] {
            #expect(ProjectFiles.isSensitive(name), "\(name)")
        }
        for name in ["main.swift", "environment.md", "README.md", "keys.swift"] {
            #expect(!ProjectFiles.isSensitive(name), "\(name)")
        }
    }

    @Test func failureMessages() {
        let failures: [ProjectFiles.Failure] = [.outside, .sensitive, .notFound, .notAFile, .notADirectory, .binary, .invalid("x")]
        #expect(Set(failures.map(\.message)).count == failures.count)
    }
}

@Suite struct SupervisorToolsTests {
    @Test func definitionsPerKind() {
        let names = { (kind: SupervisorRunKind) in SupervisorTools.definitions(for: kind).compactMap { $0["name"]?.stringValue } }
        #expect(names(.summary) == ["read_file", "list_dir", "search", "git_log", "project_tree", "find_files"])
        #expect(names(.chat) == ["read_file", "list_dir", "search", "git_status", "find_project_logos"]
            + JSONValue.appToolNames + ["propose_project_logo", "propose_session_reply"]
            + JSONValue.housekeepingReads + ["propose_cleanup"] + GitReadTools.all.map(\.name) + ProjectNavTools.all.map(\.name)
            + JSONValue.sessionWorkReads + ["pull_request"] + JSONValue.selfReadsWithProject.dropLast() + ["propose_git_action"] + JSONValue.liveSessionReads
            + ["propose_session_control", "propose_decision_review"] + JSONValue.studioReads + ["list_suggestions"] + JSONValue.planTools
            + JSONValue.delegationTools + JSONValue.memoryProposals + JSONValue.followTools)
        // A3's delegation tools are on since A6 draws their cards (`DelegationTools.isOffered`):
        // `propose_session` is theirs, once, and v1's gave way to it.
        #expect(DelegationTools.isOffered && !SupervisorToolGroup.delegation.tools.isEmpty)
        #expect(names(.chat).contains(DelegationTools.proposeSessions))
        #expect(names(.chat).filter { $0 == DelegationTools.proposeSession }.count == 1)
        // A4's memory proposals are drawn in the panel too (A6, `worksInPanel`); the delegation
        // tools, which need a project thread, are not offered there.
        let panel = ToolContext(
            kind: .chat, files: ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory())), allowsProposals: false,
            allowsPanelProposals: true)
        let inPanel = SupervisorTools.registry.offered(in: panel).map(\.name)
        #expect(inPanel.contains(MemoryTools.proposeNote) && inPanel.contains(MemoryTools.proposeRetire))
        #expect(!inPanel.contains(DelegationTools.proposeSession) && !inPanel.contains(DelegationTools.proposeSessions))
        #expect(names(.ideas)
            == ["read_file", "list_dir", "search", "git_log", "git_show", "git_diff", "git_branches", "project_tree", "find_files", "submit_ideas"])
        let read = SupervisorTools.definitions(for: .summary)[0]
        #expect(read["input_schema"]?["required"] == .array([.string("path")]))
    }

    @Test func executesReadTools() async throws {
        try await withProject { _, files in
            var remaining = 10_000
            let read = await SupervisorTools.execute(
                "read_file", input: .object(["path": .string("README.md"), "offset": .number(1), "limit": .number(1)]),
                files: files, remaining: &remaining)
            #expect(read.text == "     1\t# Demo" && !read.isError)
            #expect(remaining == 10_000 - read.text.utf8.count)
            let list = await SupervisorTools.execute("list_dir", input: .object(["path": .string(".")]), files: files, remaining: &remaining)
            #expect(list.text == "README.md\nsrc/")
            let search = await SupervisorTools.execute(
                "search", input: .object(["pattern": .string("Demo"), "path": .string(".")]), files: files, remaining: &remaining)
            #expect(search.text == "README.md:1: # Demo\nREADME.md:2: A demo project.")
            let unknown = await SupervisorTools.execute("bash", input: .object(["command": .string("rm -rf /")]), files: files, remaining: &remaining)
            #expect(unknown == ("unknown tool or missing arguments", true))
            let missing = await SupervisorTools.execute("read_file", input: .null, files: files, remaining: &remaining)
            #expect(missing.isError)
            let refused = await SupervisorTools.execute("read_file", input: .object(["path": .string("../x")]), files: files, remaining: &remaining)
            #expect(refused == (ProjectFiles.Failure.outside.message, true))
            let odd = await SupervisorTools.execute(
                "read_file", input: .object(["path": .string("README.md"), "offset": .number(1e300), "limit": .string("x")]),
                files: files, remaining: &remaining)
            #expect(!odd.isError)
        }
    }

    @Test func runAllowanceIsEnforced() async throws {
        try await withProject { _, files in
            var remaining = 5
            let first = await SupervisorTools.execute("read_file", input: .object(["path": .string("README.md")]), files: files, remaining: &remaining)
            #expect(first.text.utf8.count <= 5)
            #expect(remaining <= 0)
            let second = await SupervisorTools.execute("read_file", input: .object(["path": .string("README.md")]), files: files, remaining: &remaining)
            #expect(second == ("refused: this run has read all it may", true))
        }
    }
}
