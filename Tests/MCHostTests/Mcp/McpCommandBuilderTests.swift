import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP1: the agents' own commands for a change, as argument arrays, with a masked copy.
@Suite struct McpCommandBuilderTests {
    typealias B = McpCommandBuilder
    static let secret = McpFixtures.secret
    static let stdio = McpServerSpec(
        name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "--flag", "a b"],
        env: [McpSetting(name: "API_TOKEN", value: secret), McpSetting(name: "MODE", value: "x")])
    static let web = McpServerSpec(
        name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp",
        headers: [McpSetting(name: "Authorization", value: "Bearer " + secret)])

    @Test func claudeGetsANewServerAsJSONOnItsInput() throws {
        let add = B.invocation(.add(Self.stdio), agent: .claude)
        #expect(add.args == ["mcp", "add-json", "-s", "local", "files", "-"])
        #expect(add.shown == ["claude"] + add.args)
        let sent = try JSONDecoder().decode(JSONValue.self, from: try #require(add.input))
        #expect(sent == .object([
            "type": .string("stdio"), "command": .string("npx"), "args": .array(["-y", "--flag", "a b"].map(JSONValue.string)),
            "env": .object(["API_TOKEN": .string(Self.secret), "MODE": .string("x")]),
        ]))
        #expect(add.shownInput == #"{"args":["-y","--flag","a b"],"command":"npx","env":{"API_TOKEN":"•••","MODE":"•••"},"type":"stdio"}"#)
        // The secret is in no argument: not in the process list, not in what is shown.
        #expect(!add.args.joined().contains(Self.secret) && !(add.shownInput ?? "").contains(Self.secret))
        let web = B.invocation(.add(Self.web), agent: .claude)
        #expect(web.shownInput == #"{"headers":{"Authorization":"•••"},"type":"http","url":"https://mcp.example.com/mcp"}"#)
        #expect(String(decoding: try #require(web.input), as: UTF8.self).contains("Bearer " + Self.secret))
        let bare = McpServerSpec(name: "s", scope: .project, transport: .sse, url: "https://x.example/sse")
        #expect(B.claudeJSON(bare, masked: true) == #"{"type":"sse","url":"https://x.example/sse"}"#)
        #expect(B.claudeJSON(McpServerSpec(name: "p", scope: .user, transport: .stdio, command: "x"), masked: false)
            == #"{"args":[],"command":"x","type":"stdio"}"#)
        #expect(B.invocation(.remove(name: "files", scope: .project), agent: .claude).args == ["mcp", "remove", "-s", "project", "files"])
    }

    @Test func codexTakesItsVariablesBeforeTheProgram() {
        let spec = McpServerSpec(
            name: "files", scope: .user, transport: .stdio, command: "npx", args: ["--", "-y"], env: [McpSetting(name: "API_TOKEN", value: Self.secret)])
        let add = B.invocation(.add(spec), agent: .codex)
        #expect(add.args == ["mcp", "add", "files", "--env", "API_TOKEN=" + Self.secret, "--", "npx", "--", "-y"])
        #expect(add.shown == ["codex", "mcp", "add", "files", "--env", "API_TOKEN=•••", "--", "npx", "--", "-y"])
        #expect(add.input == nil && add.shownInput == nil)
        let web = McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp")
        #expect(B.invocation(.add(web), agent: .codex).args == ["mcp", "add", "web", "--url", "https://mcp.example.com/mcp"])
        #expect(B.invocation(.remove(name: "web", scope: .user), agent: .codex).shown == ["codex", "mcp", "remove", "web"])
        #expect(B.program(.codex) == "codex" && B.program(.claude) == "claude")
    }

    @Test func anEditRemovesFirstOnlyWhereTheCLIWouldRefuseTheSecondServer() {
        let renamed = McpServerSpec(name: "files2", scope: .local, transport: .stdio, command: "npx")
        #expect(B.steps(.replace(name: "files", scope: .local, with: Self.stdio), agent: .claude)
            == [.remove(name: "files", scope: .local), .add(Self.stdio)])
        #expect(B.steps(.replace(name: "files", scope: .user, with: Self.stdio), agent: .claude)
            == [.add(Self.stdio), .remove(name: "files", scope: .user)])
        #expect(B.steps(.replace(name: "files", scope: .local, with: renamed), agent: .claude)
            == [.add(renamed), .remove(name: "files", scope: .local)])
        // Codex's add replaces a server of the same name.
        #expect(B.steps(.replace(name: "files", scope: .user, with: Self.stdio), agent: .codex) == [.add(Self.stdio)])
        #expect(B.steps(.replace(name: "old", scope: .user, with: Self.stdio), agent: .codex)
            == [.add(Self.stdio), .remove(name: "old", scope: .user)])
        #expect(B.steps(.add(Self.web), agent: .claude) == [.add(Self.web)])
        #expect(B.steps(.remove(name: "x", scope: .user), agent: .codex) == [.remove(name: "x", scope: .user)])
    }

    @Test func listingAndReadingAreTheCLIsOwn() {
        #expect(B.listArgs(.claude) == ["mcp", "list"] && B.listArgs(.codex) == ["mcp", "list", "--json"])
        #expect(B.getArgs("web", agent: .claude) == ["mcp", "get", "web"])
        #expect(B.getArgs("web", agent: .codex) == ["mcp", "get", "web", "--json"])
    }
}

/// MCP1: what a spec without its program or address would build. The host never builds one
/// (`McpValidation` refuses it first), but the builder writes an empty field, never a crash.
@Suite struct McpCommandBuilderEdgeTests {
    @Test func aMissingProgramOrAddressIsWrittenEmpty() {
        let program = McpServerSpec(name: "p", scope: .user, transport: .stdio)
        let address = McpServerSpec(name: "a", scope: .user, transport: .http)
        #expect(McpCommandBuilder.claudeJSON(program, masked: false) == #"{"args":[],"command":"","type":"stdio"}"#)
        #expect(McpCommandBuilder.claudeJSON(address, masked: false) == #"{"type":"http","url":""}"#)
        #expect(McpCommandBuilder.codexAdd(program).args == ["mcp", "add", "p", "--", ""])
        #expect(McpCommandBuilder.codexAdd(address).args == ["mcp", "add", "a", "--url", ""])
    }
}
