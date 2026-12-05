import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A doctor run reads a project's files with anything named like a credential hidden, and
/// every line redacted. A project's `.claude/` and `.mcp.json` are read too: their JSON
/// with keys only.
@Suite struct DoctorFileToolTests {
    static let hidden = [".env", "api_token.txt", "oauth_tokens.json", ".codex/config.toml", "Client_Secret.txt",
                         "my-CREDENTIALS.md", "sub/AUTH.txt", "conf/ｔｏｋｅｎ.txt", ".claude/.credentials.json", ".claude/secrets/x.md",
                         ".config/x.txt", ".git/config"]

    static func withProject(_ body: (TempProject, ToolContext) async throws -> Void) async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        for path in hidden + ["notes.txt"] {
            try project.write(path, "needle in \(path)\n")
        }
        let context = ToolContext(kind: .doctor, files: ProjectFiles(root: project.root), allowsPanelProposals: true)
        try await body(project, context)
    }

    static func call(_ name: String, _ input: [String: JSONValue], _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: context.kind)
        return await SupervisorTools.registry.call(name, input: .object(input), context: context, allowance: &allowance)
    }

    @Test func aDoctorRunCannotReadAgentConfigOrCredentialNames() async throws {
        try await Self.withProject { _, context in
            for path in Self.hidden {
                let outcome = await Self.call(SupervisorTools.readFile, ["path": .string(path)], context)
                #expect(outcome == .refused("refused: the path may hold secrets"), "\(path)")
            }
            // Search under a hidden folder is refused; a search of the project skips hidden files.
            #expect(await Self.call(SupervisorTools.search, ["pattern": .string("needle"), "path": .string(".codex")], context)
                == .refused("refused: the path may hold secrets"))
            #expect(await Self.call(SupervisorTools.listDirectory, ["path": .string(".codex")], context)
                == .refused("refused: the path may hold secrets"))
            guard case .text(let found) = await Self.call(SupervisorTools.search, ["pattern": .string("needle")], context) else {
                Issue.record("search should answer")
                return
            }
            #expect(found.contains("notes.txt"))
            #expect(Self.hidden.allSatisfy { !found.contains("needle in \($0)") })
            guard case .text(let listed) = await Self.call(SupervisorTools.listDirectory, ["path": .string(".")], context) else {
                Issue.record("list_dir should answer")
                return
            }
            #expect(listed.contains("notes.txt") && listed.contains("src/"))
            #expect(!listed.contains("token") && !listed.contains("AUTH") && !listed.contains(".codex"))
            // An ordinary file still reads.
            guard case .text(let notes) = await Self.call(SupervisorTools.readFile, ["path": .string("notes.txt")], context) else {
                Issue.record("notes.txt should read")
                return
            }
            #expect(notes.contains("needle in notes.txt"))
        }
    }

    static func text(_ name: String, _ input: [String: JSONValue], _ context: ToolContext) async -> String {
        guard case .text(let text) = await call(name, input, context) else {
            Issue.record("\(name) \(input) should answer")
            return ""
        }
        return text
    }

    @Test func aDoctorReadsAProjectsAgentConfigWithValuesHidden() async throws {
        try await Self.withProject { project, context in
            try project.write(".mcp.json", "{\n  \"mcpServers\": {\"github\": {\"command\": \"npx\", \"env\": {\"PLAIN\": \"FAKEPLAIN needle\"}}}\n}\n")
            try project.write(".claude/settings.local.json", "{\"env\": {\"DB\": \"FAKEDB needle\"}, \"n\": 3}\n")
            try project.write(".claude/hooks/check.sh", "#!/bin/sh\nexport API_TOKEN=FAKESCRIPT\necho needle\n")
            try project.write(".claude/commands/deploy.md", "Deploy with needle and sk-ant-FAKE0123456789.\n")
            try project.write("sub/.claude/x.json", "{\"k\": \"FAKENESTED needle\"}\n")
            try project.write("config/app.json", "{\"name\": \"demo needle\", \"password\": \"FAKEPW\"}\n")
            let mcp = await Self.text(SupervisorTools.readFile, ["path": .string(".mcp.json")], context)
            #expect(mcp == "     1\t{\n     2\t  \"mcpServers\": {\"github\": {\"command\": \"‹redacted›\", \"env\": {\"PLAIN\": \"‹redacted›\"}}}\n     3\t}\n     4\t")
            let local = await Self.text(SupervisorTools.readFile, ["path": .string(".claude/settings.local.json")], context)
            #expect(local.contains("{\"env\": {\"DB\": \"‹redacted›\"}, \"n\": ‹redacted›}"))
            // A script or a note under .claude is read as lines, secrets redacted.
            let script = await Self.text(SupervisorTools.readFile, ["path": .string(".claude/hooks/check.sh")], context)
            #expect(script.contains("export API_TOKEN=‹redacted›") && script.contains("echo needle"))
            // Any other file of the project is redacted line by line as well.
            let app = await Self.text(SupervisorTools.readFile, ["path": .string("config/app.json")], context)
            #expect(app.contains("{\"name\": \"demo needle\", \"password\": ‹redacted›"))
            // A link to a config file reads as the file it is.
            try FileManager.default.createSymbolicLink(
                atPath: project.root.appendingPathComponent("plain.txt").path, withDestinationPath: ".claude/settings.local.json")
            let linked = await Self.text(SupervisorTools.readFile, ["path": .string("plain.txt")], context)
            #expect(linked.contains("\"DB\": \"‹redacted›\""))
            // Search and listings.
            // Search: a hit is shown redacted, and only when what was searched for is still in it.
            let found = await Self.text(SupervisorTools.search, ["pattern": .string("needle")], context)
            #expect(found.contains(".claude/hooks/check.sh:3: echo needle") && found.contains("config/app.json:1: {\"name\": \"demo needle\""))
            #expect(found.contains(".claude/commands/deploy.md:1: Deploy with needle and ‹redacted›."))
            #expect(!found.contains(".mcp.json") && !found.contains("settings.local.json") && !found.contains("x.json"))
            // A key can be found; its value is hidden.
            #expect(await Self.text(SupervisorTools.search, ["pattern": .string("plain")], context)
                == ".mcp.json:2: \"mcpServers\": {\"github\": {\"command\": \"‹redacted›\", \"env\": {\"PLAIN\": \"‹redacted›\"}}}")
            let listed = await Self.text(SupervisorTools.listDirectory, ["path": .string(".")], context)
            #expect(listed.contains(".claude/") && listed.contains(".mcp.json") && !listed.contains(".git") && !listed.contains(".config"))
            #expect(await Self.text(SupervisorTools.listDirectory, ["path": .string(".claude")], context) == "commands/\nhooks/\nsettings.local.json")
            for text in [mcp, local, script, app, linked, found, listed] {
                #expect(!text.contains("FAKE"))
            }
            // A hidden value cannot be confirmed by searching for it: the hit is dropped, and
            // the answer is the same as for text that is nowhere.
            for guess in ["FAKEDB", "FAKEPLAIN", "FAKEPW", "sk-ant-FAKE0123456789", "FAKESCRIPT", "FAKENESTED", "npx"] {
                #expect(await Self.text(SupervisorTools.search, ["pattern": .string(guess)], context) == "(no matches)", "\(guess)")
            }
            #expect(await Self.text(SupervisorTools.search, ["pattern": .string("nowhere-at-all")], context) == "(no matches)")
            // A continued secret and a key block in a project file go whole.
            try project.write("deploy.sh", "curl -H \"Authorization: x\" \\\n  --data FAKEDATA\n-----BEGIN KEY-----\nFAKEBLOCK\n-----END KEY-----\necho ok\n")
            let deploy = await Self.text(SupervisorTools.readFile, ["path": .string("deploy.sh")], context)
            #expect(!deploy.contains("FAKE") && deploy.contains("echo ok") && deploy.components(separatedBy: "‹redacted›").count == 6)
            // A call without what it needs is refused as before.
            for name in [SupervisorTools.readFile, SupervisorTools.listDirectory, SupervisorTools.search] {
                #expect(await Self.call(name, [:], context) == .refused("unknown tool or missing arguments"))
            }
                        // A chat is as it was: agent config is refused, other files are not redacted.
            var chat = context
            chat.kind = .chat
            #expect(await Self.call(SupervisorTools.readFile, ["path": .string(".mcp.json")], chat) == .refused("refused: the path may hold secrets"))
            #expect(await Self.call(SupervisorTools.listDirectory, ["path": .string(".claude")], chat) == .refused("refused: the path may hold secrets"))
            #expect(await Self.text(SupervisorTools.readFile, ["path": .string("config/app.json")], chat).contains("FAKEPW"))
            #expect(!(await Self.text(SupervisorTools.search, ["pattern": .string("needle")], chat)).contains(".claude"))
        }
    }

    @Test func aDoctorsFileTextIsRedactedByWhereItLies() {
        // A search line of a cut path is read as config: its start, which may have named `.claude`, is gone.
        // A search line of a cut path is read as config: its start, which may have named `.claude`, is gone.
        #expect(ProjectReadTools.doctorSearchLine("…/deep/x.json:3: {\"k\": \"v\"}", pattern: "K") == "…/deep/x.json:3: {\"k\": \"‹redacted›\"}")
        #expect(ProjectReadTools.doctorSearchLine("…/deep/x.json:3: {\"k\": \"v\"}", pattern: "v") == nil)
        #expect(ProjectReadTools.doctorSearchLine("src/a.json:3: {\"k\": \"v\"}", pattern: "v") == "src/a.json:3: {\"k\": \"v\"}")
        #expect(ProjectReadTools.doctorSearchLine("x/.mcp.json:1: \"a\": \"v\"", pattern: "a") == "x/.mcp.json:1: \"a\": \"‹redacted›\"")
        #expect(ProjectReadTools.doctorSearchLine(".claude/settings.Json.bak:1: \"a\": \"v\"", pattern: "a") == ".claude/settings.Json.bak:1: \"a\": \"‹redacted›\"")
        // The path does not count as a match: only the text does.
        #expect(ProjectReadTools.doctorSearchLine(".claude/settings.json:1: \"a\": \"settings\"", pattern: "settings") == nil)
        // A file name that holds a line mark, and a line without one, are read as config.
        #expect(ProjectReadTools.doctorSearchLine("src/a.sh:1: b.json:2: \"k\": \"v\"", pattern: "k") == "src/a.sh:1: ‹redacted›:‹redacted›: \"k\": \"‹redacted›\"")
        #expect(ProjectReadTools.doctorSearchLine("odd \"k\": \"v\"", pattern: "k") == "‹redacted› \"k\": \"‹redacted›\"")
        #expect(ProjectReadTools.doctorSearch("a.txt:1: token = FAKE\n" + ProjectFiles.searchStopped, pattern: "FAKE") == ProjectFiles.searchStopped)
        #expect(ProjectReadTools.isAgentConfig("/p/.claude/settings.json") && ProjectReadTools.isAgentConfig("/p/a/.mcp.json"))
        #expect(!ProjectReadTools.isAgentConfig("/p/.claude/hooks/x.sh") && !ProjectReadTools.isAgentConfig("/p/settings.json"))
        #expect(ProjectReadTools.isAgentConfig("/p/.claude/settings.JSON.bak") && ProjectReadTools.isAgentConfig("/p/old.mcp.json~") && !ProjectReadTools.isAgentConfig(""))
        // Below `.claude` everything is config except scripts and Markdown.
        #expect(ProjectReadTools.isAgentConfig("/p/.claude/x.yaml") && ProjectReadTools.isAgentConfig("/p/.claude/hooks/noext"))
        #expect(!ProjectReadTools.isAgentConfig("/p/.claude/agents/Notes.MD") && !ProjectReadTools.isAgentConfig("/p/.claude"))
        #expect(ProjectReadTools.numberedKeysOnly("    12\t\"a\": 5") == "    12\t\"a\": ‹redacted›" && ProjectReadTools.numberedKeysOnly("x\t\"a\": 5") == "‹redacted›\t\"a\": ‹redacted›")
        #expect(ProjectReadTools.numberedKeysOnly("no tab 5") == "‹redacted› ‹redacted› ‹redacted›")
        // The view that opens agent config is the doctor's own and hides everything else as before.
        let files = ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory()))!
        let opened = files.hidingAgentConfig.openingAgentConfig
        #expect(!opened.hides(".claude") && !opened.hides(".mcp.json") && opened.hides(".codex") && opened.hides(".env") && opened.hides(".Claude"))
        #expect(files.hidingAgentConfig.hides(".claude") && files.hidingAgentConfig.hides(".mcp.json"))
        #expect(files.openingAgentConfig.hides(".claude") && opened.hides("token.json") && opened.hides(".git"))
    }

    @Test func aChatStillReadsWhatOnlyTheDoctorHides() async throws {
        try await Self.withProject { _, doctor in
            var chat = doctor
            chat.kind = .chat
            guard case .text(let text) = await Self.call(SupervisorTools.readFile, ["path": .string("api_token.txt")], chat) else {
                Issue.record("a chat reads api_token.txt as before")
                return
            }
            #expect(text.contains("needle"))
            // What every run hides stays hidden.
            #expect(await Self.call(SupervisorTools.readFile, ["path": .string(".env")], chat) == .refused("refused: the path may hold secrets"))
        }
    }

    @Test func theNamesTheDoctorHides() {
        let files = ProjectFiles(root: URL(fileURLWithPath: NSTemporaryDirectory()))!
        let doctor = files.hidingAgentConfig
        #expect(doctor.hidesAgentConfig && !files.hidesAgentConfig)
        for name in ["auth", "OAuth.json", "tokens", "x-credential", "SECRET", ".codex", ".CODEX", "ｓｅｃｒｅｔ.txt"] {
            #expect(doctor.hides(name), "\(name)")
            #expect(!files.hides(name) || ProjectFiles.isSensitive(name), "\(name)")
        }
        for name in ["README.md", "src", "codex", "hooks.json"] {
            #expect(!doctor.hides(name), "\(name)")
        }
        // "author" holds "auth": the doctor errs on hiding it.
        #expect(doctor.hides("author"))
    }

    @Test func projectReadToolsNameTheirKinds() {
        let kinds = ProjectReadTools.all.map(\.kinds)
        #expect(kinds.prefix(3).allSatisfy { $0 == [.summary, .ideas, .chat, .doctor] })
        #expect(kinds.dropFirst(3).allSatisfy { $0 == [.chat] })
        #expect(SupervisorRunKind.projectKinds == [.summary, .ideas, .chat])
    }
}
