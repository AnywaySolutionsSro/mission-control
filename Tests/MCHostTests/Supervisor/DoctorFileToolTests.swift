import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A doctor run reads a project's files with agent config and anything named like a
/// credential hidden: those are read later only through redacted readers (S15).
@Suite struct DoctorFileToolTests {
    static let hidden = [".env", "api_token.txt", "oauth_tokens.json", ".codex/config.toml", "Client_Secret.txt",
                         "my-CREDENTIALS.md", "sub/AUTH.txt", "conf/ｔｏｋｅｎ.txt", ".claude/settings.json", ".mcp.json"]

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
