import AppKit
import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Spec §7a rows 6–9 in the window: each failure the user can act on has a banner that
/// says what failed and what they can do.
@MainActor
@Suite(.snapshots(record: .missing))
struct FailureBannerTests {
    static let now = Fixtures.now

    static func session(_ status: SessionStatus, agent: AgentKind = .claude) -> SessionInfo {
        SessionInfo(id: "s-f", name: "repo-f", projectPath: "/p/repo", status: status, lastActivity: now, task: nil, agent: agent)
    }

    static func lifecycle(paused: SessionPause? = nil, crashed: Bool = false, needsLogin: Bool = false) -> SessionLifecycleState {
        SessionLifecycleState(
            sessionId: "s-f", needsLogin: needsLogin, model: nil, effort: nil, restartAvailable: false, busy: false, paused: paused,
            crashed: crashed)
    }

    static let atLimit = SubscriptionUsage(
        fiveHourPercent: 100, fiveHourResetsAt: now.addingTimeInterval(3_600), sevenDayPercent: nil, sevenDayResetsAt: nil,
        observedAt: now)

    func banners(
        _ session: SessionInfo, paused: SessionPause? = nil, crashed: Bool = false, needsLogin: Bool = false,
        usage: SubscriptionUsage? = nil
    ) -> [SessionBanner] {
        SessionBanner.banners(
            for: session, lifecycle: Self.lifecycle(paused: paused, crashed: crashed, needsLogin: needsLogin), catalog: nil,
            usage: usage, now: Self.now)
    }

    @Test func bannersNameTheFailure() {
        #expect(banners(Self.session(.idle), paused: .diskFull) == [.paused(.diskFull)])
        #expect(banners(Self.session(.errored), crashed: true) == [.crashed])
        #expect(banners(Self.session(.errored, agent: .codex), crashed: true) == [.crashed])
        // Only a crash the host reported: a failed turn or a refused conversation is no crash.
        #expect(banners(Self.session(.errored)).isEmpty)
        // Not once an agent runs again, and never beside the sign-in, which comes first.
        #expect(banners(Self.session(.idle), crashed: true).isEmpty)
        #expect(banners(Self.session(.errored), crashed: true, needsLogin: true) == [.loginRequired(.claude)])
        // A pause comes first: nothing else moves until it ends.
        #expect(banners(Self.session(.errored), paused: .unknown, crashed: true) == [.paused(.unknown), .crashed])
        // A turn the limit stopped leaves the session idle: the banner says when it resets.
        #expect(banners(Self.session(.idle), usage: Self.atLimit) == [.usageLimit(resetsAt: Self.now.addingTimeInterval(3_600))])
        #expect(banners(Self.session(.errored), usage: Self.atLimit) == [.usageLimit(resetsAt: Self.now.addingTimeInterval(3_600))])
        // Not while a turn runs, and never for Codex, whose windows are not these.
        #expect(banners(Self.session(.working), usage: Self.atLimit).isEmpty)
        #expect(banners(Self.session(.idle, agent: .codex), usage: Self.atLimit).isEmpty)
    }

    @Test func eachSaysWhatFailedAndWhatToDo() {
        let disk = SessionBanner.paused(.diskFull)
        #expect(disk.title(agentName: "Claude") == "The Studio's disk is full")
        #expect(disk.message(now: Self.now).contains("Free some space"))
        #expect(SessionBanner.paused(.unknown).title(agentName: "Claude") == "The Studio paused this session")
        #expect(SessionBanner.crashed.title(agentName: "Claude") == "Claude stopped unexpectedly")
        #expect(SessionBanner.crashed.message(now: Self.now) == "The conversation is kept. Resume continues it.")
        for banner in [disk, .paused(.unknown), .crashed] {
            #expect(banner.isUrgent)
            #expect(!banner.symbol.isEmpty)
            #expect(!banner.message(now: Self.now).isEmpty)
        }
        #expect(Set([disk.id, SessionBanner.crashed.id]) == ["paused", "crashed"])

        var resumed = 0
        let actions = SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: { resumed += 1 })
        actions.button(for: .crashed)?.perform()
        #expect(resumed == 1)
        #expect(actions.button(for: .crashed)?.title == "Resume")
        #expect(actions.button(for: disk) == nil)
        // A pause clears by itself: there is nothing to press.
    }

    @Test func resumeAsksTheHostForACrashedSession() {
        let now = Self.now
        let model = AppModel(now: now, clock: { now })
        var sent: [ClientMessage] = []
        model.onSend = { sent.append($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [Self.session(.errored), Self.session(.idle).renamed("s-g")], pending: [])))
        model.resume(sessionId: "s-f")
        model.resume(sessionId: "s-g")
        #expect(sent == [.resumeSession(sessionId: "s-f")])
    }

    @Test func theBannersResumeIsTheSessions() throws {
        let model = SessionViewSnapshotTests.open("s-e5d2", items: nil)
        var sent: [ClientMessage] = []
        model.onSend = { sent.append($0) }
        #expect(model.banners(for: "s-e5d2").isEmpty)
        model.apply(.sessionLifecycle(SessionLifecycleState(
            sessionId: "s-e5d2", needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false, crashed: true)))
        #expect(model.banners(for: "s-e5d2") == [.crashed])
        SessionView(model: model, session: try #require(model.selectedSession), host: nil).resumeCrashed()
        #expect(sent == [.resumeSession(sessionId: "s-e5d2")])
    }

    @Test func snapshots() {
        for (banner, name) in [(SessionBanner.paused(.diskFull), "banner-paused"), (.crashed, "banner-crashed")] {
            let row = Canvas(alignment: .top) {
                SessionBanners(
                    banners: [banner], agent: .claude, now: Self.now,
                    actions: SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: {}), trailingGap: 0,
                    onDismiss: { _ in })
                    .frame(width: 520)
            }
            assertAppearances(of: row, size: SnapshotSize.gallery, named: name)
        }
    }
}

private extension SessionInfo {
    func renamed(_ id: String) -> SessionInfo {
        SessionInfo(
            id: id, name: name, projectPath: projectPath, status: status, lastActivity: lastActivity, task: task, agent: agent)
    }
}
