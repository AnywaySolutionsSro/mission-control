import Foundation
import Testing
@testable import MCHost

/// F2: an agent's environment is the app's own without API keys and without the app's own
/// variables, so a session can only ever run on the subscription.
struct AgentEnvironmentTests {
    @Test func scrubbingRemovesKeysAndKeepsTheRest() {
        let env = AgentEnvironment.scrubbed(
            [
                "ANTHROPIC_API_KEY": "k", "CLAUDECODE": "1", "CODEX_HOME": "/x", "MC_SESSION_ID": "s",
                "OPENAI_API_KEY": "k", "HOME": "/h", "PATH": "/old",
            ], path: "/new")
        #expect(env == ["HOME": "/h", "PATH": "/new"])
    }

    @Test func everyStrippedNameAndPrefixGoes() {
        let base = [
            "CLAUDE_CODE_OAUTH_TOKEN": "t", "CLAUDE": "1", "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_CODE_USE_BEDROCK": "1", "CLAUDE_CONFIG_DIRS": "/x", "ANTHROPIC_AUTH_TOKEN": "t",
            "ANTHROPIC_BASE_URL": "u", "MC_HOOK_SOCKET": "/s", "CODEX_API_KEY": "k", "OPENAI_API_KEY": "k",
            "CODEX_HOME": "/c",
        ]
        #expect(AgentEnvironment.scrubbed(base, path: nil).isEmpty)
        #expect(AgentEnvironment.strippedPrefixes == ["CLAUDE", "ANTHROPIC", "MC_"])
        #expect(AgentEnvironment.strippedNames == ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_HOME"])
    }

    /// Terminal parity: a user who keeps Claude's files elsewhere gets the same files here.
    @Test func claudesConfigFolderStaysWhileTheRestOfItsPrefixGoes() {
        let env = AgentEnvironment.scrubbed(
            [
                "CLAUDE_CONFIG_DIR": "/Users/u/.claude-work", "CLAUDECODE": "1", "CLAUDE_CODE_OAUTH_TOKEN": "t",
                "CLAUDE_CODE_ENTRYPOINT": "cli", "CLAUDE_CODE_SSE_PORT": "1", "HOME": "/h",
            ], path: nil)
        #expect(env == ["CLAUDE_CONFIG_DIR": "/Users/u/.claude-work", "HOME": "/h"])
        #expect(AgentEnvironment.keptNames == ["CLAUDE_CONFIG_DIR"])
    }

    @Test func namesThatOnlyLookAlikeStay() {
        let base = ["MCP_TIMEOUT": "1", "CODEX_SANDBOX": "s", "OPENAI_BASE": "b", "claude": "lower", "XANTHROPIC": "x"]
        #expect(AgentEnvironment.scrubbed(base, path: nil) == base)
    }

    @Test func withoutALoginPathTheOldPathStays() {
        #expect(AgentEnvironment.scrubbed(["PATH": "/old"], path: nil) == ["PATH": "/old"])
        #expect(AgentEnvironment.scrubbed([:], path: "/new") == ["PATH": "/new"])
    }
}
