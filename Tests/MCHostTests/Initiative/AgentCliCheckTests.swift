import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Agent CLI updates from the agent inventory (task G8, spec §17.1): Claude and Codex updates
/// with the app's own Update, and a warning, with no action, for a Codex outside the one
/// minor this Octopod supports.
@Suite struct AgentCliCheckTests {
    static let minor = "0.172"

    static func status(
        _ agent: AgentKind, _ version: String?, latest: String? = nil, update: Bool? = nil, installed: Bool = true
    ) -> AgentStatus {
        AgentStatus(
            agent: agent, installed: installed, usable: true, path: nil, version: version, loggedIn: true, loginExpiresAt: nil,
            updateAvailable: update, latestVersion: latest, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false)
    }

    static func facts(_ agents: [AgentStatus]) -> [SuggestionFact] {
        AgentCliCheck.facts(agents, supportedCodexMinor: minor)
    }

    @Test func aClaudeUpdateUsesTheAppsUpdate() throws {
        let found = Self.facts([Self.status(.claude, "2.1.332", latest: "2.1.340", update: true)])
        let fact = try #require(found.first)
        #expect(found.count == 1)
        #expect(fact.kind == .agentUpdate && fact.subject == "claude" && fact.projectPath == nil)
        #expect(fact.title == "Update Claude Code 2.1.332 → 2.1.340")
        #expect(fact.action == .updateAgent(.claude) && fact.urgency == .info && fact.facts == "2.1.332->2.1.340")
        #expect(fact.id == "agentUpdate:claude")
    }

    @Test func aCodexUpdateInsideTheSupportedMinorIsAnUpdate() throws {
        let found = Self.facts([Self.status(.codex, "0.172.1", latest: "0.172.3", update: true)])
        let fact = try #require(found.first)
        #expect(found.count == 1)
        #expect(fact.kind == .agentUpdate && fact.subject == "codex" && fact.action == .updateAgent(.codex))
        #expect(fact.title == "Update Codex 0.172.1 → 0.172.3")
    }

    @Test func aCodexBeyondTheSupportedMinorIsAWarningWithNoAction() throws {
        let found = Self.facts([Self.status(.codex, "0.180.0")])
        let fact = try #require(found.first)
        #expect(found.count == 1)
        #expect(fact.kind == .agentUnsupported && fact.urgency == .soon && fact.action == .none)
        #expect(fact.title == "Codex 0.180 is not supported by this Octopod")
        #expect(fact.subject == "codex" && fact.facts == "installed 0.180.0")
        #expect(fact.detail.contains("0.180.0") && fact.detail.contains(Self.minor))
        // Even with an update offered beyond it: one warning, never an update.
        let both = Self.facts([Self.status(.codex, "0.180.0", latest: "0.181.0", update: true)])
        #expect(both.map(\.kind) == [.agentUnsupported] && both.first?.title == "Codex 0.180 is not supported by this Octopod")
    }

    @Test func anUpdateBeyondTheSupportedMinorIsTheSameWarningAndNoUpdate() throws {
        let found = Self.facts([Self.status(.codex, "0.172.1", latest: "0.180.2", update: true)])
        let fact = try #require(found.first)
        #expect(found.count == 1)
        #expect(fact.kind == .agentUnsupported && fact.urgency == .soon && fact.action == .none)
        #expect(fact.title == "Codex 0.180 is not supported by this Octopod")
        #expect(fact.detail.contains("do not update yet") && fact.facts == "latest 0.180.2")
        #expect(!found.contains { $0.action == .updateAgent(.codex) })
    }

    @Test func anOlderCodexIsWarnedAndOfferedAnUpdateIntoTheMinor() {
        let old = Self.facts([Self.status(.codex, "0.160.4")])
        #expect(old.map(\.title) == ["Codex 0.160 is not supported by this Octopod"])
        let fixable = Self.facts([Self.status(.codex, "0.160.4", latest: "0.172.3", update: true)])
        #expect(fixable.map(\.kind) == [.agentUnsupported, .agentUpdate])
        #expect(fixable.last?.action == .updateAgent(.codex) && fixable.last?.title == "Update Codex 0.160.4 → 0.172.3")
    }

    @Test func versionsThatDoNotPassThePatternDropTheItem() {
        let hostile = [
            "-1.0.0", "1.0.0; rm -rf ~", "", "2.1.332 (Claude Code)", String(repeating: "1", count: 70), "1.0.0\n2.0.0",
            "2.1.332\u{202E}", "v", "１.２.３",
        ]
        for bad in hostile {
            #expect(Self.facts([Self.status(.claude, bad, latest: "2.1.340", update: true)]).isEmpty, "\(bad)")
            #expect(Self.facts([Self.status(.claude, "2.1.332", latest: bad, update: true)]).isEmpty, "\(bad)")
            #expect(Self.facts([Self.status(.codex, bad)]).isEmpty, "\(bad)")
            #expect(Self.facts([Self.status(.codex, "0.172.1", latest: bad, update: true)]).isEmpty, "\(bad)")
        }
        // A version that passes the pattern but holds no N.N.N says nothing.
        #expect(Self.facts([Self.status(.codex, "abc")]).isEmpty)
        #expect(Self.facts([Self.status(.codex, "0.172.1", latest: "next", update: true)]).isEmpty)
    }

    @Test func nothingIsSaidWithoutAnUpdateOrAnInstall() {
        let quiet: [AgentStatus] = [
            Self.status(.claude, "2.1.332"),
            Self.status(.claude, "2.1.332", latest: "2.1.340", update: false),
            Self.status(.claude, "2.1.332", latest: "2.1.340", update: nil),
            Self.status(.claude, "2.1.332", latest: nil, update: true),
            Self.status(.claude, "2.1.340", latest: "2.1.332", update: true),
            Self.status(.claude, "2.1.340", latest: "2.1.340", update: true),
            Self.status(.claude, nil, latest: "2.1.340", update: true),
            Self.status(.claude, "2.1.332", latest: "2.1.340", update: true, installed: false),
            Self.status(.codex, "0.172.1"),
            Self.status(.codex, "0.180.0", installed: false),
            Self.status(.unknown, "1.0.0", latest: "2.0.0", update: true),
        ]
        for status in quiet {
            #expect(Self.facts([status]).isEmpty, "\(status)")
        }
    }

    @Test func aSupportedMinorThatDoesNotParseSaysNothingAboutCodex() {
        let codex = [Self.status(.codex, "0.180.0", latest: "0.181.0", update: true)]
        for bad in ["", "0", "0.172.1", "x.y", "-0.172", "0.172 ", "1234567.1"] {
            #expect(AgentCliCheck.facts(codex, supportedCodexMinor: bad).isEmpty, "\(bad)")
        }
        // Claude does not depend on it.
        let claude = [Self.status(.claude, "2.1.332", latest: "2.1.340", update: true)]
        #expect(AgentCliCheck.facts(claude, supportedCodexMinor: "").count == 1)
    }

    @Test func aRepeatedAgentIsReportedOnce() {
        let twice = Self.facts([
            Self.status(.claude, "2.1.332", latest: "2.1.340", update: true),
            Self.status(.claude, "2.1.333", latest: "2.1.341", update: true),
        ])
        #expect(twice.map(\.title) == ["Update Claude Code 2.1.332 → 2.1.340"])
    }

    @Test(.timeLimit(.minutes(1))) func theLoopReadsTheInventory() async {
        let agents = [Self.status(.claude, "2.1.332", latest: "2.1.340", update: true), Self.status(.codex, "0.180.0")]
        let check = AgentCliInitiative(agents: { agents })
        #expect(check.id == "agents" && check.kinds == [.agentUpdate, .agentUnsupported])
        #expect(check.interval == AgentCliInitiative.every)
        let result = await check.run(CheckRunner(""), tools: InitiativeFixtures.none)
        #expect(result == .facts(AgentCliCheck.facts(agents, supportedCodexMinor: CodexVersionGate.supported), skipped: 0))
        // Before the first inventory, nothing is known: the old items stay.
        #expect(await AgentCliInitiative(agents: { [] }).run(CheckRunner(""), tools: InitiativeFixtures.none) == .failed("the agent inventory is not known yet"))
    }
}
