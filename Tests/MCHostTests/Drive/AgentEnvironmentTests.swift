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
            "CLAUDE_CODE_OAUTH_TOKEN": "t", "CLAUDE": "1", "ANTHROPIC_AUTH_TOKEN": "t", "ANTHROPIC_BASE_URL": "u",
            "MC_HOOK_SOCKET": "/s", "CODEX_API_KEY": "k", "OPENAI_API_KEY": "k", "CODEX_HOME": "/c",
        ]
        #expect(AgentEnvironment.scrubbed(base, path: nil).isEmpty)
        #expect(AgentEnvironment.strippedPrefixes == ["CLAUDE", "ANTHROPIC", "MC_"])
        #expect(AgentEnvironment.strippedNames == ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_HOME"])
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
