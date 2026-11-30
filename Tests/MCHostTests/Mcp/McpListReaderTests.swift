import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// MCP1: what the CLIs print is read strictly and bounded, and no value reaches an entry.
@Suite struct McpListReaderTests {
    typealias R = McpListReader

    static func data(_ text: String) -> Data { Data(text.utf8) }

    @Test func claudesListGivesEachServerItsStateAndKind() {
        let servers = R.claudeList(Self.data(McpFixtures.claudeList))
        #expect(servers.map(\.name) == ["files", "web", "shared", "broken", "off", "claude.ai Example"])
        #expect(servers.map(\.state) == [.connected, .needsAuth, .pending, .failed, .disabled, .connected])
        #expect(servers.map(\.transport) == [.stdio, .http, .sse, .stdio, .stdio, .stdio])
        // Awaiting approval is the project's `.mcp.json`; a connector's name is not the CLI's to take back.
        #expect(servers[2].scope == .project && servers[0].scope == .unknown && servers[5].scope == .unknown)
        #expect(servers[3].issue == "CONNECTION_CLOSED: Connection closed")
    }

    @Test func aStatusIsReadByItsMarkWhereverTheCommandSaysDash() {
        #expect(R.claudeState("! Connected · tools fetch failed").0 == .failed)
        #expect(R.claudeState("- Not configured").0 == .failed)
        #expect(R.claudeState("✘ Connection error").0 == .failed)
        #expect(R.claudeState("? something new").0 == .unknown)
        let line = "x: tool - run - ✓ Connected"
        let servers = R.claudeList(Self.data(line))
        #expect(servers.count == 1 && servers[0].state == .connected)
        // Lines without a status, a repeated name, and an empty one are skipped.
        let odd = R.claudeList(Self.data("no status here\nx: y - ✓ Connected\nx: y - ✘ Failed\n: z - ✓ Connected\r\n"))
        #expect(odd.map(\.name) == ["x"])
    }

    /// A line whose first `: ` comes after its status names no server: it is skipped, never
    /// read as a range that runs backwards.
    @Test func aLineWithItsNameAfterItsStatusIsSkipped() {
        #expect(R.claudeList(Self.data("x - ✓ Connected: y")).isEmpty)
        #expect(R.claudeList(Self.data("x - ✓ a: b\nok: run - ✓ Connected")).map(\.name) == ["ok"])
    }

    @Test func claudesGetGivesTheScopeAndKeepsValuesOnTheHost() throws {
        let files = try #require(R.claudeGet(Self.data(McpFixtures.claudeGetFiles), name: "files"))
        #expect(files.scope == .local && files.state == .connected && files.transport == .stdio)
        #expect(files.command == "npx" && files.args == ["-y", "example-server"])
        #expect(files.value(of: "API_TOKEN", header: false) == McpFixtures.secret)
        let entry = files.entry
        #expect(entry.envNames == ["API_TOKEN"] && entry.isEditable)
        #expect(!String(decoding: try JSONEncoder().encode(entry), as: UTF8.self).contains(McpFixtures.secret))
        let web = try #require(R.claudeGet(Self.data(McpFixtures.claudeGetWeb), name: "web"))
        #expect(web.scope == .user && web.transport == .http && web.url == "https://mcp.example.com/mcp")
        #expect(web.entry.headerNames == ["Authorization"] && web.value(of: "authorization", header: true) == "Bearer " + McpFixtures.secret)
        #expect(web.value(of: "Missing", header: true) == nil)
        let broken = try #require(R.claudeGet(Self.data(McpFixtures.claudeGetBroken), name: "broken"))
        #expect(broken.scope == .project && broken.issue == "CONNECTION_CLOSED: Connection closed")
        // Another server's output, or none, is nothing.
        #expect(R.claudeGet(Self.data(McpFixtures.claudeGetFiles), name: "web") == nil)
        #expect(R.claudeGet(Data(), name: "web") == nil)
    }

    @Test func aHostileGetIsBoundedAndSkipsWhatItCannotTakeBack() throws {
        let many = (0..<80).map { "    V\($0)=x" }.joined(separator: "\n")
        let text = """
            s:
              Scope: Managed settings
              Type: websocket
              Command: run\u{1B}[2Jme
              Environment:
                1BAD=x
                NOEQUALS
            \(many)
              Headers:
                Bad Header: y
                X-Ok: z
                nocolon
            """
        let server = try #require(R.claudeGet(Self.data(text), name: "s"))
        #expect(server.scope == .unknown && server.transport == .unknown)
        // Shown text is cleaned: the escape sequence is gone.
        #expect(server.command?.contains("\u{1B}") == false && server.command?.hasPrefix("run") == true)
        #expect(server.env.count == McpValidation.maxSettings && !server.env.contains { $0.name == "1BAD" })
        #expect(server.headers.map(\.name) == ["X-Ok"])
        #expect(R.claudeScope("Dynamic config") == .unknown)
    }

    @Test func codexsListIsJSONAndItsStatesAreWhatItKnowsWithoutConnecting() throws {
        let servers = try #require(R.codexList(Self.data(McpFixtures.codexList)))
        #expect(servers.map(\.name) == ["files", "web", "off", "odd", "-bad"])
        #expect(servers.map(\.state) == [.unknown, .needsAuth, .disabled, .unknown, .unknown])
        #expect(servers.map(\.scope) == [.user, .user, .user, .user, .unknown])
        #expect(servers[0].args == ["-y", "example server"] && servers[0].entry.envNames == ["API_TOKEN"])
        #expect(servers[1].transport == .http && servers[1].entry.headerNames == ["X-Key"] && servers[3].transport == .unknown)
        #expect(R.codexList(Self.data("not json")) == nil && R.codexList(Self.data(#"{"a":1}"#)) == nil)
        #expect(R.codexList(Data(repeating: 0x20, count: R.maxOutputBytes + 1)) == nil)
        let get = #"{"name":"files","transport":{"type":"stdio","command":"npx","env":{"API_TOKEN":"v"}}}"#
        #expect(R.codexGet(Self.data(get), name: "files")?.value(of: "API_TOKEN", header: false) == "v")
        #expect(R.codexGet(Self.data(get), name: "other") == nil && R.codexGet(Self.data("[]"), name: "files") == nil)
    }

    @Test func theLastStatusMarkOfALineWinsAndCarriageReturnsGo() {
        let servers = R.claudeList(Self.data("x: run --flag - ! b - ✓ Connected\r\ny: z - ✘ Failed\r"))
        #expect(servers.map(\.name) == ["x", "y"] && servers.map(\.state) == [.connected, .failed])
        #expect(R.lines(Self.data("a\r\nb")) == ["a", "b"])
        // Indented lines under a section Octopod does not read are skipped, and so is a field
        // after the first section (M2).
        let get = R.claudeGet(Self.data("s:\n  Scope: User config\n  Extra:\n    anything=here\n  Type: stdio"), name: "s")
        #expect(get?.env.isEmpty == true && get?.scope == .user && get?.transport == .unknown)
        // A Codex server's variables, sorted by name.
        let codex = #"[{"name":"s","transport":{"type":"stdio","command":"x","env":{"ZED":"1","ALPHA":"2"}}}]"#
        #expect(R.codexList(Self.data(codex))?.first?.env.map(\.name) == ["ALPHA", "ZED"])
    }

    @Test func outputIsCutBeforeItIsReadAndListsAreCapped() {
        let lines = (0..<300).map { "s\($0): x - ✓ Connected" }.joined(separator: "\n")
        #expect(R.claudeList(Self.data(lines)).count == R.maxServers)
        let huge = Data(repeating: 0x61, count: R.maxOutputBytes * 2)
        #expect(R.lines(huge).first?.utf8.count == R.maxOutputBytes)
        #expect(R.keptName("\u{202E}", agent: .claude) == nil)
        #expect(R.keptName("ok name", agent: .claude)! == ("ok name", false))
        #expect(R.shown(String(repeating: "é", count: 900), max: 10).count == 10)
    }
}
