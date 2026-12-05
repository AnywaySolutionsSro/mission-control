import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// What `claude mcp list|get` and `codex mcp list|get --json` print, in the shapes the
/// installed CLIs printed in a sandbox home (MCP1 report), with placeholder names and values.
enum McpFixtures {
    static let secret = "secret-value-123"

    static let claudeList = """
        Checking MCP server health…

        files: npx -y example-server - ✓ Connected
        web: https://mcp.example.com/mcp (HTTP) - ! Needs authentication
        shared: https://shared.example.com/sse (SSE) - ⏸ Pending approval (run `claude` to approve)
        broken: /usr/bin/false --flag a - ✘ Failed to connect — CONNECTION_CLOSED: Connection closed
        off: x  - ⊘ Disabled for this project (re-enable via /mcp)
        claude.ai Example: https://claude.ai/x - ✓ Connected
        """

    static let claudeGetFiles = """
        files:
          Scope: Local config (private to you in this project)
          Status: ✓ Connected
          Type: stdio
          Command: npx
          Args: -y example-server
          Environment:
            API_TOKEN=\(secret)

        To remove this server, run: claude mcp remove files -s local
        """

    static let claudeGetWeb = """
        web:
          Scope: User config (available in all your projects)
          Status: ! Needs authentication
          Type: http
          URL: https://mcp.example.com/mcp
          Headers:
            Authorization: Bearer \(secret)
          OAuth: client_id configured

        To remove this server, run: claude mcp remove web -s user
        """

    static let claudeGetBroken = """
        broken:
          Scope: Project config (shared via .mcp.json)
          Status: ✘ Failed to connect
          Issue: CONNECTION_CLOSED: Connection closed
          Type: stdio
          Command: /usr/bin/false
          Args: --flag a
        """

    static let codexList = """
        [
          {"name":"files","enabled":true,"disabled_reason":null,"transport":{"type":"stdio","command":"npx","args":["-y","example server"],
           "env":{"API_TOKEN":"\(secret)"},"env_vars":[],"cwd":null},"auth_status":"unsupported"},
          {"name":"web","enabled":true,"transport":{"type":"streamable_http","url":"https://mcp.example.com/mcp","bearer_token_env_var":null,
           "http_headers":{"X-Key":"\(secret)"}},"auth_status":"not_logged_in"},
          {"name":"off","enabled":false,"transport":{"type":"stdio","command":"x","args":[]},"auth_status":"unsupported"},
          {"name":"odd","enabled":true,"transport":{"type":"websocket"},"auth_status":"unsupported"},
          {"name":"files","enabled":true,"transport":{"type":"stdio","command":"dup"}},
          {"name":"-bad","enabled":true,"transport":{"type":"stdio","command":"y"}},
          {"enabled":true}
        ]
        """

    static func output(_ text: String, status: Int32 = 0, stderr: String = "") -> HookProcessOutput {
        HookProcessOutput(status: status, timedOut: false, stdout: Data(text.utf8), stderr: Data(stderr.utf8))
    }
}

/// An agent CLI that runs nothing: each call is recorded and answered by `respond`.
final class FakeMcpCli: HookProcessRunning {
    private let calls = Mutex<[HookProcessCall]>([])
    private let respond: @Sendable (HookProcessCall) -> HookProcessOutput

    init(_ respond: @escaping @Sendable (HookProcessCall) -> HookProcessOutput) {
        self.respond = respond
    }

    var seen: [HookProcessCall] { calls.withLock { $0 } }
    var argLists: [[String]] { seen.map(\.args) }

    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput {
        calls.withLock { $0.append(call) }
        return respond(call)
    }

    /// A Claude CLI with the fixtures' servers; `change` answers add and remove.
    static func claude(change: HookProcessOutput = McpFixtures.output("Added.")) -> FakeMcpCli {
        FakeMcpCli { call in
            switch Array(call.args.prefix(3)) {
            case ["mcp", "list"]: McpFixtures.output(McpFixtures.claudeList)
            case ["mcp", "get", "files"]: McpFixtures.output(McpFixtures.claudeGetFiles)
            case ["mcp", "get", "web"]: McpFixtures.output(McpFixtures.claudeGetWeb)
            case ["mcp", "get", "broken"]: McpFixtures.output(McpFixtures.claudeGetBroken)
            case ["mcp", "get", "off"]: McpFixtures.output("No MCP server named \"off\".", status: 1)
            default: change
            }
        }
    }
}
