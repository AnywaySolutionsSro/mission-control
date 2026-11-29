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
        #expect(AgentEnvironment.strippedPrefixes == ["CLAUDE", "ANTHROPIC", "CODEX", "OPENAI", "AZURE_OPENAI", "AI_AGENT", "MC_"])
        #expect(AgentEnvironment.strippedSuffixes == ["_API_KEY", "_API_BASE", "_API_URL", "_API_HOST", "_BASE_URL"])
    }

    /// Z0 M-8: a provider's address or key in the app's environment would send a session's
    /// requests elsewhere, or bill them: none reaches an agent, whichever provider.
    @Test func providerAddressesAndKeysGo() {
        let base = [
            "OPENAI_BASE_URL": "https://proxy.example.com", "OPENAI_ORG_ID": "org", "OPENAI_PROJECT_ID": "p",
            "ANTHROPIC_BASE_URL": "https://proxy.example.com", "AZURE_OPENAI_ENDPOINT": "https://x.example.com",
            "LITELLM_API_BASE": "u", "OLLAMA_BASE_URL": "u", "MISTRAL_API_KEY": "k", "GEMINI_API_KEY": "k",
            "OPENROUTER_API_URL": "u", "PROVIDER_API_HOST": "h", "CODEX_SANDBOX": "seatbelt", "AI_AGENT": "claude-code",
        ]
        #expect(AgentEnvironment.scrubbed(base, path: nil).isEmpty)
        // What the CLIs and their tools need stays, and so does Claude's own folder.
        let kept = ["HOME": "/h", "LANG": "en_US.UTF-8", "HTTPS_PROXY": "http://proxy.example.com", "CLAUDE_CONFIG_DIR": "/c"]
        #expect(AgentEnvironment.scrubbed(kept, path: nil) == kept)
        // The terminal windows are scrubbed by the same list, without case.
        for name in base.keys {
            #expect(TmuxController.isLeakedVariable(name), "\(name)")
            #expect(TmuxController.isLeakedVariable(name.lowercased()), "\(name)")
        }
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
        let base = ["MCP_TIMEOUT": "1", "BASE_URL": "b", "MY_API_KEYRING": "k", "claude": "lower", "XANTHROPIC": "x", "XOPENAI": "x"]
        #expect(AgentEnvironment.scrubbed(base, path: nil) == base)
    }

    @Test func withoutALoginPathTheOldPathStays() {
        #expect(AgentEnvironment.scrubbed(["PATH": "/old"], path: nil) == ["PATH": "/old"])
        #expect(AgentEnvironment.scrubbed([:], path: "/new") == ["PATH": "/new"])
    }
}
