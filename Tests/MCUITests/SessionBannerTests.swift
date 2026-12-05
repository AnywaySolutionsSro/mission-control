import Foundation
@testable import MCHost
import MCProtocol
import Testing
@testable import MCUI

/// The open session's banners (spec §6, §7.3, §8): what each fact the host reports shows,
/// and that a banner appearing takes neither the keyboard nor the reading position.
@MainActor
struct SessionBannerTests {
    static let now = Fixtures.now

    static func session(
        _ status: SessionStatus = .idle, agent: AgentKind = .codex, restriction: SessionRestriction? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: "s-b", name: "repo-b", projectPath: "/p/repo", status: status, lastActivity: now, task: nil, agent: agent,
            restriction: restriction)
    }

    static func catalog(_ mcp: [McpServerInfo]) -> SessionCatalog {
        SessionCatalog(sessionId: "s-b", commands: [], agents: [], models: [], modes: [], mcp: mcp)
    }

    static func lifecycle(needsLogin: Bool) -> SessionLifecycleState {
        SessionLifecycleState(sessionId: "s-b", needsLogin: needsLogin, model: nil, effort: nil, restartAvailable: false, busy: false)
    }

    static func status(_ agent: AgentKind, usable: Bool, version: String?) -> AgentStatus {
        AgentStatus(
            agent: agent, installed: true, usable: usable, path: nil, version: version, loggedIn: true, loginExpiresAt: nil,
            updateAvailable: nil, latestVersion: nil, models: [], defaultModel: nil, defaultEffort: nil, isDefault: false)
    }

    func banners(
        _ session: SessionInfo, lifecycle: SessionLifecycleState? = nil, catalog: SessionCatalog? = nil,
        usage: SubscriptionUsage? = nil, agent: AgentStatus? = nil
    ) -> [SessionBanner] {
        SessionBanner.banners(for: session, lifecycle: lifecycle, catalog: catalog, usage: usage, agent: agent, now: Self.now)
    }

    @Test func aHealthySessionShowsNone() {
        #expect(banners(Self.session()).isEmpty)
        #expect(banners(
            Self.session(), lifecycle: Self.lifecycle(needsLogin: false),
            catalog: Self.catalog([McpServerInfo(name: "github", state: .connected, toolCount: 2)]),
            agent: Self.status(.codex, usable: true, version: "0.172.0")).isEmpty)
    }

    @Test func anUntrustedFolderSaysHowToTrustIt() {
        #expect(banners(Self.session(restriction: .untrustedFolder)) == [.untrustedFolder])
        #expect(SessionBanner.untrustedFolder.message(now: Self.now).contains("open the session in a terminal"))
    }

    @Test func mcpServersThatNeedASignInAreNamed() {
        let catalog = Self.catalog([
            McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil),
            McpServerInfo(name: "github", state: .connected, toolCount: 3),
        ])
        #expect(banners(Self.session(), catalog: catalog) == [.mcpNeedsAuth(["cloudflare"])])
        #expect(SessionBanner.mcpNeedsAuth(["cloudflare"]).title(agentName: "Codex") == "MCP server cloudflare needs you to sign in")
        // Names are capped, and ones sanitizing would change or that cannot be sent back are left out.
        let many = Self.catalog(
            [McpServerInfo(name: "evil\u{1B}[2J\u{202E}", state: .needsAuth, toolCount: nil), McpServerInfo(name: "", state: .needsAuth, toolCount: nil)]
                + (0..<20).map { McpServerInfo(name: "m\($0)", state: .needsAuth, toolCount: nil) })
        guard case .mcpNeedsAuth(let names) = banners(Self.session(), catalog: many).first else {
            Issue.record("an MCP banner")
            return
        }
        #expect(names.count == SessionBanner.maxServers)
        #expect(names.first == "m0")
        #expect(SessionBanner.mcpNeedsAuth(names).title(agentName: "Codex") == "MCP servers need you to sign in")
        #expect(SessionBanner.mcpNeedsAuth(["m0", "m1"]).message(now: Self.now) == "m0, m1: their tools are off until you sign in.")
    }

    @Test func everyOtherFactHasItsBannerInOrder() {
        let usage = SubscriptionUsage(
            fiveHourPercent: 100, fiveHourResetsAt: Self.now.addingTimeInterval(3_600), sevenDayPercent: 99,
            sevenDayResetsAt: Self.now.addingTimeInterval(7_200), observedAt: Self.now)
        let all = banners(
            Self.session(.errored, agent: .claude, restriction: .untrustedFolder), lifecycle: Self.lifecycle(needsLogin: true),
            catalog: Self.catalog([McpServerInfo(name: "x", state: .needsAuth, toolCount: nil)]), usage: usage,
            agent: Self.status(.claude, usable: false, version: "9.9.9\u{1B}[0m"))
        #expect(all == [
            .loginRequired(.claude), .unsupportedVersion("9.9.9"), .usageLimit(resetsAt: Self.now.addingTimeInterval(3_600)),
            .untrustedFolder, .mcpNeedsAuth(["x"]),
        ])
        #expect(banners(Self.session(.interrupted)) == [.interrupted])
        // The limit shows only for a Claude session no turn runs in, and not once both windows
        // reset. An errored session the host did not say crashed shows no crash.
        #expect(banners(Self.session(.errored, agent: .codex), usage: usage).isEmpty)
        #expect(banners(Self.session(.idle, agent: .claude), usage: usage) == [.usageLimit(resetsAt: Self.now.addingTimeInterval(3_600))])
        #expect(banners(Self.session(.working, agent: .claude), usage: usage).isEmpty)
        let reset = SubscriptionUsage(
            fiveHourPercent: 100, fiveHourResetsAt: Self.now.addingTimeInterval(-1), sevenDayPercent: nil, sevenDayResetsAt: nil,
            observedAt: Self.now)
        #expect(banners(Self.session(.errored, agent: .claude), usage: reset).isEmpty)
        let unknownReset = SubscriptionUsage(
            fiveHourPercent: 100, fiveHourResetsAt: nil, sevenDayPercent: nil, sevenDayResetsAt: nil, observedAt: Self.now)
        #expect(banners(Self.session(.errored, agent: .claude), usage: unknownReset) == [.usageLimit(resetsAt: nil)])
        // Another agent's inventory row, or a usable one, says nothing about this session.
        #expect(banners(Self.session(), agent: Self.status(.claude, usable: false, version: "1")).isEmpty)
        #expect(banners(Self.session(), agent: Self.status(.codex, usable: false, version: nil)).isEmpty)
        #expect(banners(Self.session(), agent: Self.status(.codex, usable: false, version: "\u{1B}[0m")) == [.unsupportedVersion("")])
    }

    @Test func eachBannerSaysWhatItIsAndOffersTheRightAction() {
        let now = Self.now
        let cases: [SessionBanner] = [
            .untrustedFolder, .mcpNeedsAuth(["a"]), .loginRequired(.codex), .interrupted, .unsupportedVersion("0.1"),
            .unsupportedVersion(""), .usageLimit(resetsAt: now.addingTimeInterval(5_400)), .usageLimit(resetsAt: nil),
        ]
        for banner in cases {
            #expect(!banner.title(agentName: "Codex").isEmpty)
            #expect(!banner.message(now: now).isEmpty)
            #expect(!banner.symbol.isEmpty)
        }
        #expect(SessionBanner.loginRequired(.codex).title(agentName: "Codex") == "Codex needs you to sign in")
        #expect(SessionBanner.unsupportedVersion("0.1").title(agentName: "Codex") == "Codex 0.1 isn't supported")
        #expect(SessionBanner.usageLimit(resetsAt: now.addingTimeInterval(5_400)).message(now: now).hasPrefix("It resets in 1h"))
        #expect(cases.filter(\.isUrgent) == [.loginRequired(.codex), .unsupportedVersion("0.1"), .unsupportedVersion(""),
                                              .usageLimit(resetsAt: now.addingTimeInterval(5_400)), .usageLimit(resetsAt: nil)])

        var done: [String] = []
        let actions = SessionBannerActions(
            openInTerminal: { done.append("terminal") }, signIn: { done.append("sign-in") }, openMcp: { done.append("mcp") },
            resume: { done.append("resume") })
        for banner in cases {
            actions.button(for: banner)?.perform()
        }
        #expect(done == ["terminal", "mcp", "sign-in", "terminal", "terminal"])
        #expect(actions.button(for: .untrustedFolder)?.key == "⌘T")
    }

    /// Spec §8a.4/§8a.5: a banner appearing changes neither the keyboard's owner, nor the
    /// turn cursor, nor whether the conversation follows its tail.
    @Test func aBannerAppearingTakesNeitherFocusNorTheReadingPosition() throws {
        let now = Self.now
        let model = AppModel(now: now, clock: { now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-21c9")
        model.apply(.timeline(sessionId: "s-21c9", items: TimelineFixtures.withPlan, reset: true))
        #expect(model.focusComposer())
        let store = try #require(model.selectedTimeline)
        store.follower.scrolled(isNearBottom: false, userInteracting: true)
        let following = store.follower.isFollowing
        #expect(model.banners(for: "s-21c9").isEmpty)

        let info = try #require(model.sessions.first { $0.id == "s-21c9" })
        model.apply(.sessionUpdated(info.with(restriction: .untrustedFolder)))
        #expect(model.banners(for: "s-21c9") == [.untrustedFolder])
        #expect(model.isComposerFocused)
        #expect(store.follower.isFollowing == following)
        #expect(model.selectedTimeline === store)
        #expect(model.banners(for: "s-nope").isEmpty)
    }

    /// Settings › Agents names the Codex version the host's gate accepts, and says trust is
    /// given in a terminal.
    @Test func settingsNameTheSupportedCodexAndWhereTrustIsGiven() {
        #expect(AgentSettingsCard.supportedCodex == CodexVersionGate.supported)
        #expect(AgentSettingsCard.notes(for: .claude).isEmpty)
        #expect(AgentSettingsCard.notes(for: .codex) == [
            "Octopod supports Codex 0.172.x; another version opens in a terminal only",
            "Trust questions are answered in a terminal",
        ])
    }
}
