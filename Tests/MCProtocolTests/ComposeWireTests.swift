import Foundation
import Testing
@testable import MCProtocol

/// The wire additions of task I3: apps in the catalog, the statements a laptop signs for a
/// command or a mode, the modes' breadth and an agent's unusable reason.
@Suite(.timeLimit(.minutes(1))) struct ComposeWireTests {
    @Test func aCatalogCarriesAppsAndAnOlderOneHasNone() throws {
        let catalog = SessionCatalog(sessionId: "s", commands: [], agents: [], models: [], modes: [], mcp: [], apps: ["Linear"])
        let line = try LineCodec.encode(catalog)
        #expect(try LineCodec.decode(SessionCatalog.self, from: line).apps == ["Linear"])
        let older = Data(#"{"sessionId":"s","commands":[],"agents":[],"models":[],"modes":[],"mcp":[]}"#.utf8)
        #expect(try JSONDecoder().decode(SessionCatalog.self, from: older).apps == [])
        let odd = Data(#"{"sessionId":"s","apps":[1,2]}"#.utf8)
        #expect(try JSONDecoder().decode(SessionCatalog.self, from: odd).apps == [])
    }

    @Test func aCommandProofFitsThatCommandOnly() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let off = PresenceStatement.command(sessionId: "s", command: .mcpToggle(server: "github", enabled: false))
        let on = PresenceStatement.command(sessionId: "s", command: .mcpToggle(server: "github", enabled: true))
        let elsewhere = PresenceStatement.command(sessionId: "t", command: .mcpToggle(server: "github", enabled: false))
        #expect(off.message(signedAt: at) != on.message(signedAt: at))
        #expect(off.message(signedAt: at) != elsewhere.message(signedAt: at))
        #expect(String(decoding: off.message(signedAt: at), as: UTF8.self).hasPrefix("mc-presence-1|command|mcpToggle|"))
        #expect(PresenceStatement.canonical(.reloadPlugins) == #"{"reloadPlugins":{}}"#)
        let bypass = PresenceStatement.setMode(sessionId: "s", mode: .bypass).message(signedAt: at)
        #expect(String(decoding: bypass, as: UTF8.self).hasPrefix("mc-presence-1|mode|bypass|"))
        #expect(bypass != PresenceStatement.setMode(sessionId: "s", mode: .acceptEdits).message(signedAt: at))
    }

    @Test func theModesAreOrderedByWhatTheyAllow() {
        #expect(PermissionMode.allCases.sorted { $0.breadth < $1.breadth } == [.plan, .rules, .acceptEdits, .bypass])
        #expect(PermissionMode.plan.isNarrower(than: .bypass))
        #expect(!PermissionMode.acceptEdits.isNarrower(than: .rules))
    }

    @Test func dryRunsAndReadsNeedNoPresence() {
        #expect(!SessionCommand.rewindFiles(itemId: "i", dryRun: true).needsPresence)
        #expect(SessionCommand.rewindFiles(itemId: "i", dryRun: false).needsPresence)
        #expect(SessionCommand.unknown.needsPresence)
        #expect(!SessionCommand.context.needsPresence)
    }

    @Test func anAgentStatusSaysWhyItIsUnusable() throws {
        let status = AgentStatus(
            agent: .codex, installed: true, usable: false, path: "/x", version: "0.180.0", loggedIn: nil, loginExpiresAt: nil,
            updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false,
            unusableReason: "Octopod supports Codex 0.172; this Mac has 0.180.0")
        let line = try LineCodec.encode(status)
        #expect(try LineCodec.decode(AgentStatus.self, from: line) == status)
        let older = #"{"agent":"claude","installed":true,"usable":true,"models":[],"isDefault":true}"#
        #expect(try JSONDecoder().decode(AgentStatus.self, from: Data(older.utf8)).unusableReason == nil)
    }
}
