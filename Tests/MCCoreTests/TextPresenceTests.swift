import Foundation
import MCProtocol
import Testing
@testable import MCCore

/// SEC2 (review I2, I4): which text from a laptop needs a proof bound to it.
struct TextPresenceTests {
    private let base = "/work/app"
    private func needs(_ text: String, agent: AgentKind = .claude, names: Set<String> = []) -> Bool {
        TextPresence.needsPresence(text, agent: agent, base: base, roots: [base], configNames: names)
    }

    @Test func mentionsInsideTheCheckoutAreFree() {
        #expect(!needs("see @README.md and @Sources/App/main.swift#L3"))
        #expect(!needs("@./docs/../README.md"))
        #expect(!needs("@/work/app/Package.swift"))
        #expect(!needs("ask @agent-reviewer, mail me@example.com, or a lone @ sign"))
        #expect(!needs("trailing @"))
        #expect(!needs("plain text"))
    }

    @Test func mentionsOutsideTheCheckoutOrOfSecretsNeedAProof() {
        #expect(needs("Quote it: @/Users/someone/.ssh/id_ed25519"))
        #expect(needs("@/etc/hosts"))
        #expect(needs("@~/notes.txt"))
        #expect(needs("@../other/file"))
        #expect(needs("@/work/application/file"))
        #expect(needs("@/../../etc"))
        #expect(needs("@.env"))
        #expect(needs("@config/.aws/credentials"))
        #expect(needs("@\"/etc/my file\" please"))
        #expect(needs("@'/etc/unclosed"))
        // Format scalars are dropped, other controls too, white space is kept.
        #expect(needs("@\u{200B}/etc/hosts"))
        #expect(!needs("a\u{7}b\n@README.md\t"))
        // Look-alikes count as what they look like.
        #expect(needs("\u{FF20}\u{FF0F}etc\u{FF0F}hosts"))
    }

    @Test func onlyThePartBelowTheRootIsCheckedForSecrets() {
        let root = "/Users/me/.config/secrets-manager"
        let free = ["@MainActor", "me@example.com", "@README.md", "@\(root)/Sources/a.swift", "@.ssh/../README.md"]
        for text in free { #expect(!TextPresence.needsPresence(text, agent: .claude, base: root, roots: [root]), "\(text)") }
        #expect(TextPresence.needsPresence("@.env", agent: .claude, base: root, roots: [root]))
        #expect(TextPresence.needsPresence("@\(root)/.git/config", agent: .claude, base: root, roots: [root]))
        // The deepest root a path is under is the one measured from.
        #expect(!TextPresence.isFree("/p/w/.git/x", base: "/p", roots: ["/p", "/p/w"]))
        #expect(TextPresence.isFree("/p/.claude/w/x", base: "/p", roots: ["/p", "/p/.claude/w"]))
    }

    @Test func aCommandsTextIsWhatItCarriesToTheAgent() {
        #expect(TextPresence.text(of: .compact(instructions: "keep it")) == "keep it")
        #expect(TextPresence.text(of: .compact(instructions: nil)) == nil)
        #expect(TextPresence.text(of: .goal("ship")) == "ship")
        #expect(TextPresence.text(of: .review(.custom("look"))) == "look")
        #expect(TextPresence.text(of: .review(.uncommitted)) == nil)
        #expect(TextPresence.text(of: .context) == nil)
    }

    @Test func quotedMentionsRunToTheirClosingQuote() {
        #expect(TextPresence.mentions(in: "a @\"x y\" b @z @'q") == ["x y", "z", "q"])
        #expect(TextPresence.riskyMentions("@/a @/a @b", base: base, roots: [base]) == ["/a"])
    }

    @Test func configWritingCommandsNeedAProofForClaude() {
        for name in TextPresence.claudeConfigCommands { #expect(needs("/\(name) something")) }
        #expect(needs("  /CONFIG"))
        #expect(needs("\u{FF0F}agents"))
        #expect(!needs("/compact"))
        #expect(!needs("not /config"))
        #expect(!needs("/config", agent: .codex))
        // A catalog row marked as writing the configuration, by name or alias, any agent.
        #expect(needs("/init", agent: .codex, names: ["init"]))
        #expect(needs("/Settings", names: ["Settings"]))
        let rows = [
            AgentCommandInfo(name: "config", summary: "", argumentHint: nil, aliases: ["settings"], source: .builtin,
                             route: .passthrough, changesUserConfig: true),
            AgentCommandInfo(name: "clear", summary: "", argumentHint: nil, aliases: ["reset"], source: .builtin,
                             route: .passthrough, changesUserConfig: false),
        ]
        #expect(TextPresence.configNames(rows) == ["config", "settings"])
        #expect(TextPresence.configCommand("/settings x", agent: .codex, configNames: ["settings"]) == "settings")
    }
}
