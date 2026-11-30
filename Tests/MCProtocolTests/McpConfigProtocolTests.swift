import Foundation
import Testing
@testable import MCProtocol

/// The wire of MCP server management: the messages, the masking of secrets in a preview, the
/// presence statement, and the rules a server's settings must meet.
@Suite struct McpConfigProtocolTests {
    static let path = "/projects/example"
    static let token = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    static let stdio = McpServerSpec(
        name: "files", scope: .local, transport: .stdio, command: "npx", args: ["-y", "example-server"],
        env: [McpSetting(name: "API_TOKEN", value: "secret-value")])
    static let web = McpServerSpec(
        name: "web", scope: .user, transport: .http, url: "https://mcp.example.com/mcp",
        headers: [McpSetting(name: "Authorization", value: "Bearer secret-value")])

    static func preview(_ change: McpChange = .add(stdio), input: String? = nil) -> McpChangePreview {
        McpChangePreview(
            token: token, agent: .claude, projectPath: path, change: change, directory: path,
            commands: [["claude", "mcp", "add-json", "-s", "local", "files", "-"]], input: input,
            expiresAt: Date(timeIntervalSince1970: 1_000))
    }

    @Test func theMessagesRoundTripAndNeedTheFeature() throws {
        let messages: [ClientMessage] = [
            .listMcpServers(agent: .claude, projectPath: Self.path), .listMcpServers(agent: .codex, projectPath: nil),
            .previewMcpChange(agent: .claude, projectPath: Self.path, change: .add(Self.stdio)),
            .previewMcpChange(agent: .claude, projectPath: nil, change: .replace(name: "old", scope: .user, with: Self.web)),
            .previewMcpChange(agent: .codex, projectPath: nil, change: .remove(name: "files", scope: .user)),
            .confirmMcpChange(token: Self.token), .confirmMcpChange(token: Self.token, proof: PresenceProof(signedAt: Date(timeIntervalSince1970: 1_000), signature: Data([1]))),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
            #expect(message.requiredFeature == .mcpServers)
            #expect(!message.isServed(by: [.grants]) && message.isServed(by: [.mcpServers]))
        }
        #expect(HostFeature.current.contains(.mcpServers))
        #expect(ClientMessage.listMcpServers(agent: .claude, projectPath: nil).requestName == RequestName.listMcpServers)
        #expect(messages[2].requestName == RequestName.previewMcpChange && messages[5].requestName == RequestName.confirmMcpChange)
        #expect(messages[0].errorSubject.path == Self.path && messages[1].errorSubject.path == nil)
        #expect(messages[5].errorSubject.itemId == Self.token.uuidString)
        let entry = McpServerEntry(name: "files", scope: .local, transport: .stdio, command: "npx", state: .connected)
        let replies: [ServerMessage] = [
            .mcpServers(McpServerList(agent: .claude, projectPath: Self.path, servers: [entry])),
            .mcpServers(McpServerList(agent: .codex, projectPath: nil, servers: [], failure: "Codex is not installed.")),
            .mcpChangePreview(Self.preview()),
            .mcpChangeResult(McpChangeResult(agent: .claude, projectPath: nil, serverName: "files", succeeded: true, message: "Added.")),
        ]
        for reply in replies {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(reply)) == reply)
        }
    }

    @Test func aPreviewNeverCarriesASecretValue() throws {
        let preview = Self.preview(.replace(name: "web", scope: .user, with: Self.web))
        guard case .replace(_, _, let spec) = preview.change else { Issue.record("not a replace"); return }
        #expect(spec.headers == [McpSetting(name: "Authorization", value: nil)])
        #expect(Self.preview().change == .add(Self.stdio.masked))
        #expect(Self.stdio.masked.env == [McpSetting(name: "API_TOKEN", value: nil)] && Self.stdio.masked.args == Self.stdio.args)
        // One built from the wire with a value in it is masked too.
        let unmasked = try JSONEncoder().encode(Self.preview()).replacingSecret()
        let decoded = try JSONDecoder().decode(McpChangePreview.self, from: unmasked)
        #expect(decoded.change == .add(Self.stdio.masked))
        #expect(!String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("secret-value"))
        #expect(McpChange.remove(name: "x", scope: .local).masked == .remove(name: "x", scope: .local))
        #expect(McpChange.add(Self.web).serverName == "web" && McpChange.remove(name: "x", scope: .user).serverName == "x")
    }

    @Test func aCommandLineIsShownQuotedOnlyWhereItMustBe() {
        let preview = McpChangePreview(
            token: Self.token, agent: .codex, projectPath: nil, change: .remove(name: "a", scope: .user), directory: "/",
            commands: [["codex", "mcp", "add", "files", "--env", "K=•••", "--", "/bin/my tool", "it's", ""], ["codex", "mcp", "remove", "a"]],
            input: nil, expiresAt: .now)
        #expect(preview.displayLines == ["codex mcp add files --env 'K=•••' -- '/bin/my tool' 'it'\\''s' ''", "codex mcp remove a"])
        #expect(McpCommandText.shown("https://x.example/mcp?a=b") == "'https://x.example/mcp?a=b'")
        #expect(preview.id == Self.token)
    }

    @Test func aProofOfOnePreviewNeverRunsAnother() {
        let at = Date(timeIntervalSince1970: 1_000)
        let statement = PresenceStatement.mcpChange(Self.preview())
        let others = [
            McpChangePreview(
                token: UUID(), agent: .claude, projectPath: Self.path, change: .add(Self.stdio), directory: Self.path,
                commands: Self.preview().commands, input: nil, expiresAt: .now),
            McpChangePreview(
                token: Self.token, agent: .claude, projectPath: Self.path, change: .add(Self.stdio), directory: Self.path,
                commands: [["claude", "mcp", "add-json", "-s", "user", "files", "-"]], input: nil, expiresAt: .now),
            Self.preview(input: #"{"type":"stdio"}"#),
            McpChangePreview(
                token: Self.token, agent: .codex, projectPath: Self.path, change: .add(Self.stdio), directory: Self.path,
                commands: Self.preview().commands, input: nil, expiresAt: .now),
            McpChangePreview(
                token: Self.token, agent: .claude, projectPath: nil, change: .add(Self.stdio), directory: Self.path,
                commands: Self.preview().commands, input: nil, expiresAt: .now),
        ]
        for other in others {
            #expect(PresenceStatement.mcpChange(other).message(signedAt: at) != statement.message(signedAt: at))
        }
        #expect(String(decoding: statement.message(signedAt: at), as: UTF8.self).hasPrefix("mc-presence-1|mcp-change|00000000-0000-0000-0000-0000000000b1|"))
    }

    @Test func aScopeOrTransportFromANewerHostIsUnknownAndNotEditable() throws {
        #expect(try JSONDecoder().decode(McpScope.self, from: Data(#""managed""#.utf8)) == .unknown)
        #expect(try JSONDecoder().decode(McpTransport.self, from: Data(#""ws""#.utf8)) == .unknown)
        #expect(try JSONDecoder().decode(McpScope.self, from: Data(#""project""#.utf8)) == .project)
        let entry = McpServerEntry(name: "x", scope: .unknown, transport: .unknown, state: .unknown)
        #expect(!entry.isEditable && entry.id == "unknown/x")
        let live = McpServerEntry(name: "x", scope: .user, transport: .http, state: .unknown).with(state: .needsAuth, toolCount: 3, signInSession: "s-1")
        #expect(live.isEditable && live.state == .needsAuth && live.toolCount == 3 && live.signInSession == "s-1")
    }
}

/// The rules for a server's settings.
@Suite struct McpValidationTests {
    typealias V = McpValidation

    static func stdio(_ command: String? = "npx", args: [String] = [], env: [McpSetting] = [], name: String = "files") -> McpServerSpec {
        McpServerSpec(name: name, scope: .local, transport: .stdio, command: command, args: args, env: env)
    }

    static func http(_ url: String? = "https://mcp.example.com/mcp", headers: [McpSetting] = [], scope: McpScope = .user) -> McpServerSpec {
        McpServerSpec(name: "web", scope: scope, transport: .http, url: url, headers: headers)
    }

    @Test func namesAreTheCLIsOwnAndNeverAnOption() {
        #expect(V.isServerName("my-server_2", agent: .claude) && V.isServerName("a", agent: .codex))
        #expect(V.isServerName("org/tool@1.0:x", agent: .codex) && !V.isServerName("org/tool", agent: .claude))
        for bad in ["", "-dash", "bad name", "tab\tname", "émoji🙂", String(repeating: "a", count: 65), "a\u{0}b", "..x\u{202E}"] {
            #expect(!V.isServerName(bad, agent: .claude) && !V.isServerName(bad, agent: .codex))
        }
        #expect(!V.isServerName("ok", agent: .unknown))
        #expect(V.problem(with: Self.stdio(name: "-x"), agent: .claude) == V.nameProblem(.claude))
        #expect(V.nameProblem(.codex).contains("@"))
    }

    @Test func eachAgentOffersItsOwnScopesAndTransports() {
        #expect(V.scopes(for: .claude) == [.local, .project, .user] && V.scopes(for: .codex) == [.user] && V.scopes(for: .unknown).isEmpty)
        #expect(V.transports(for: .codex) == [.stdio, .http] && V.transports(for: .unknown).isEmpty)
        #expect(V.problem(with: Self.stdio(), agent: .codex) == "Choose where the server is kept.")
        let sse = McpServerSpec(name: "s", scope: .user, transport: .sse, url: "https://x.example/sse")
        #expect(V.problem(with: sse, agent: .claude) == nil)
        #expect(V.problem(with: sse, agent: .codex) == "This agent can't add a server of that kind.")
        let unknown = McpServerSpec(name: "s", scope: .user, transport: .unknown)
        #expect(V.problem(with: unknown, agent: .claude) == "This agent can't add a server of that kind.")
        #expect(V.problem(with: McpServerSpec(name: "s", scope: .unknown, transport: .stdio, command: "x"), agent: .claude) != nil)
    }

    @Test func aProgramIsOnePathWithArgumentsAsTheyAre() {
        #expect(V.problem(with: Self.stdio(args: ["-y", "pkg", "with space", "🙂", "e\u{301}"]), agent: .claude) == nil)
        for command in [nil, "", "-rf", " npx", "npx ", "a\nb", String(repeating: "x", count: 1_025)] as [String?] {
            #expect(V.problem(with: Self.stdio(command), agent: .claude)?.hasPrefix("Enter the program") == true)
        }
        #expect(V.problem(with: Self.stdio(args: ["a\u{7}"]), agent: .claude)?.hasPrefix("Arguments") == true)
        #expect(V.problem(with: Self.stdio(args: Array(repeating: "a", count: 65)), agent: .claude)?.hasPrefix("Arguments") == true)
        #expect(V.problem(with: Self.stdio(args: [String(repeating: "a", count: 4_097)]), agent: .claude)?.hasPrefix("Arguments") == true)
        let mixed = McpServerSpec(name: "files", scope: .local, transport: .stdio, command: "npx", url: "https://x.example")
        #expect(V.problem(with: mixed, agent: .claude) == "A program server has no address or headers.")
    }

    @Test func variablesNeedNamesAndValuesUnlessAnEditKeepsThem() {
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "TOKEN", value: "v")]), agent: .claude) == nil)
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "1TOKEN", value: "v")]), agent: .claude)?.hasPrefix("A variable name") == true)
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "A-B", value: "v")]), agent: .claude)?.hasPrefix("A variable name") == true)
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "T", value: "a"), McpSetting(name: "T", value: "b")]), agent: .claude)
            == "Each environment variable once.")
        let keep = Self.stdio(env: [McpSetting(name: "TOKEN", value: nil)])
        #expect(V.problem(with: keep, agent: .claude) == "Enter a value for TOKEN.")
        #expect(V.problem(with: keep, agent: .claude, keeping: true) == nil)
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "T", value: "a\nb")]), agent: .claude)?.contains("line break") == true)
        #expect(V.problem(with: Self.stdio(env: [McpSetting(name: "T", value: String(repeating: "a", count: 8_193))]), agent: .claude) != nil)
        let many = (0..<65).map { McpSetting(name: "V\($0)", value: "x") }
        #expect(V.problem(with: Self.stdio(env: many), agent: .claude) == "Use at most 64 environment variables.")
        #expect(!V.isEnvName("") && !V.isEnvName(String(repeating: "A", count: 129)) && V.isEnvName("_A1"))
    }

    @Test func anAddressIsHttpWithoutCredentials() {
        #expect(V.problem(with: Self.http(), agent: .claude) == nil && V.problem(with: Self.http("http://127.0.0.1:9/mcp"), agent: .codex) == nil)
        for url in [nil, "", "ftp://x.example", "https://user:pw@x.example", "https://", "https://x.example/\\a", "https://exämple.com",
                    "https://x.example/ a", "https://x.example/" + String(repeating: "a", count: 2_048)] as [String?] {
            #expect(V.problem(with: Self.http(url), agent: .claude)?.hasPrefix("Enter an http") == true)
        }
        let withProgram = McpServerSpec(name: "web", scope: .user, transport: .http, command: "x", url: "https://x.example")
        #expect(V.problem(with: withProgram, agent: .claude)?.hasPrefix("A server at an address") == true)
    }

    @Test func headersAreClaudesOnlyAndOnceEachWhateverTheCase() {
        let auth = McpSetting(name: "Authorization", value: "Bearer x")
        #expect(V.problem(with: Self.http(headers: [auth]), agent: .claude) == nil)
        #expect(V.problem(with: Self.http(headers: [auth]), agent: .codex) == "Codex takes no headers from Octopod. Remove them.")
        #expect(V.problem(with: Self.http(headers: [auth, McpSetting(name: "authorization", value: "y")]), agent: .claude) == "Each header once.")
        #expect(V.problem(with: Self.http(headers: [McpSetting(name: "Bad Header", value: "y")]), agent: .claude)?.hasPrefix("A header name") == true)
        #expect(V.problem(with: Self.http(headers: [McpSetting(name: "X", value: "a\r\nInjected: 1")]), agent: .claude) != nil)
        #expect(V.problem(with: Self.http(headers: [McpSetting(name: "X", value: "a\u{202E}b")]), agent: .claude) != nil)
    }
}

private extension Data {
    /// The preview's JSON with the masked value put back, as a peer might send it.
    func replacingSecret() throws -> Data {
        let text = String(decoding: self, as: UTF8.self)
        return Data(text.replacingOccurrences(of: #"{"name":"API_TOKEN"}"#, with: #"{"name":"API_TOKEN","value":"secret-value"}"#).utf8)
    }
}

/// MCP1 fix round 1: the new rules and messages.
@Suite struct McpReviewFixProtocolTests {
    typealias V = McpValidation

    @Test func aBearerTokenVariableIsANameForCodexAddressesOnly() {
        let web = { (name: String) in McpServerSpec(name: "web", scope: .user, transport: .http, url: "https://x.example", bearerTokenEnvVar: name) }
        #expect(V.problem(with: web("WEB_TOKEN"), agent: .codex) == nil)
        #expect(V.problem(with: web("1BAD"), agent: .codex)?.hasPrefix("The token's variable name") == true)
        #expect(V.problem(with: web("WEB_TOKEN"), agent: .claude) == "Only a Codex address server reads its token from a variable.")
        let program = McpServerSpec(name: "p", scope: .user, transport: .stdio, command: "x", bearerTokenEnvVar: "T")
        #expect(V.problem(with: program, agent: .codex) == "Only a Codex address server reads its token from a variable.")
        #expect(web("T").masked.bearerTokenEnvVar == "T")
    }

    @Test func headersGoOnlyOverHttpsOrToThisMac() {
        let auth = [McpSetting(name: "Authorization", value: "Bearer x")]
        let at = { (url: String) in McpServerSpec(name: "w", scope: .user, transport: .http, url: url, headers: auth) }
        #expect(V.problem(with: at("http://mcp.example.com/mcp"), agent: .claude)?.hasPrefix("Headers go only over https") == true)
        for url in ["https://mcp.example.com/mcp", "http://localhost:9/mcp", "http://127.0.0.1:9/mcp", "http://[::1]:9/mcp", "HTTP://LOCALHOST:9"] {
            #expect(V.problem(with: at(url), agent: .claude) == nil, "\(url)")
        }
        #expect(V.problem(with: McpServerSpec(name: "w", scope: .user, transport: .http, url: "http://mcp.example.com"), agent: .claude) == nil)
    }

    @Test func withoutAProjectOnlyTheUsersOwnScope() {
        let local = McpServerSpec(name: "s", scope: .local, transport: .stdio, command: "x")
        #expect(V.problem(with: local, agent: .claude, userOnly: true) == "Choose where the server is kept.")
        #expect(V.problem(with: local, agent: .claude) == nil)
    }

    @Test func theNewMessagesRoundTrip() throws {
        let token = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!
        let discard = ClientMessage.discardMcpChange(token: token)
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(discard)) == discard)
        #expect(discard.requiredFeature == .mcpServers && discard.errorSubject.itemId == token.uuidString)
        for output in [CommandOutput.signInPage(url: "https://x.example", callbackPort: 43117), .signInPage(url: "https://x.example", callbackPort: nil)] {
            #expect(try JSONDecoder().decode(CommandOutput.self, from: JSONEncoder().encode(output)) == output)
        }
        let entry = McpServerEntry(name: "s", scope: .user, transport: .stdio, state: .connected, argsFromText: true, isCut: true, bearerTokenEnvVar: "T")
        #expect(entry.isEditable && !entry.canEdit)
        let live = entry.with(state: .failed, toolCount: nil, signInSession: nil)
        #expect(live.argsFromText && live.isCut && live.bearerTokenEnvVar == "T")
    }
}
