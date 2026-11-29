import AppKit
import MCHost
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum RecoveryFixtures {
    static func interrupted(_ count: Int) -> [SessionInfo] {
        let projects = ["atelier", "ledger", "harbor", "orbit", "quill", "tundra"]
        return (0..<count).map { n in
            Fixtures.session(
                "r-\(String(format: "%04x", 0xa1c0 + n))", project: projects[n % projects.count], status: .interrupted,
                age: Double(600 + 60 * n), task: n == 1 ? nil : "Finish the migration of step \(n + 1)",
                agent: n == 2 ? .codex : .claude)
        }
    }

    @MainActor static func model(interrupted count: Int, connection: ConnectionState = .connected) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions + interrupted(count), pending: [])))
        return model
    }

    static let items: [ReadinessItem] = [
        ReadinessItem(id: "sleep", title: "System sleep", state: .warning,
                      detail: "Sleeps after 10 min idle. Sessions keep it awake while they run, but an idle Studio can drop off the network.",
                      fix: "sudo pmset -a sleep 0"),
        ReadinessItem(id: "womp", title: "Wake for network access", state: .ok, detail: "An ssh connection wakes the Studio."),
        ReadinessItem(id: "autorestart", title: "Restart after a power failure", state: .warning,
                      detail: "Off: after a power cut the Studio stays off until someone presses the button.",
                      fix: "sudo pmset -a autorestart 1"),
        ReadinessItem(id: "remoteLogin", title: "Remote Login (ssh)", state: .ok, detail: "The MacBook can reach the host over ssh."),
        ReadinessItem(id: "tailscale", title: "Tailscale", state: .warning,
                      detail: "Not found. Tailscale gives the MacBook a private route to the Studio from anywhere.",
                      fix: "brew install --cask tailscale"),
        ReadinessItem(id: "fileVault", title: "FileVault", state: .warning,
                      detail: "On: after a crash or power cut the Studio stops at the unlock screen. For a planned restart, unlock it once in advance:",
                      fix: "sudo fdesetup authrestart"),
        ReadinessItem(id: "loginItem", title: "Opens at login", state: .unknown, detail: "Couldn’t tell.", fix: "never shown"),
    ]
}

@MainActor
@Suite struct RecoveryModelTests {
    @Test func listsAndResumesOnlyInterruptedSessions() {
        let model = RecoveryFixtures.model(interrupted: 2)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let rows = model.interruptedSessions
        #expect(rows.count == 2)
        model.resume(sessionId: "nope")
        model.resume(sessionId: Fixtures.sessions[0].id)
        #expect(sent.all.isEmpty)
        model.resume(sessionId: rows[0].id)
        #expect(sent.all == [.resumeSession(sessionId: rows[0].id)])
        model.resumeAllInterrupted()
        #expect(sent.all.count == 3)
        #expect(model.toast?.message == "Resuming 2 sessions")
    }

    /// S10 review: a session that does more without asking than `rules` is resumed with a
    /// proof from a laptop; declined, nothing is sent.
    @Test func aSessionThatDoesNotAskIsResumedWithAProof() async {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(ConnectionState.connected)
        let wide = SessionInfo(
            id: "r-wide", name: "mc-atelier-r-wide", projectPath: "/Users/someone/code/atelier", status: .interrupted,
            lastActivity: Fixtures.now, task: nil, agent: .claude, permissionMode: .acceptEdits)
        model.apply(.event(seq: 1, .snapshot(sessions: [wide], pending: [])))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        signer.declines = true
        model.resume(sessionId: wide.id)
        #expect(await eventually { signer.signed.count == 1 })
        #expect(sent.all.isEmpty)
        signer.declines = false
        model.resumeAllInterrupted()
        #expect(await eventually { sent.all.count == 1 })
        guard case .resumeSession(wide.id, _?)? = sent.all.last else {
            Issue.record("expected a proven resumeSession")
            return
        }
        #expect(signer.signed.last == .resume(sessionId: wide.id, mode: .acceptEdits))
    }

    @Test func resumingOneOrNoneWordsItSo() {
        let one = RecoveryFixtures.model(interrupted: 1)
        one.resumeAllInterrupted()
        #expect(one.toast?.message == "Resuming 1 session")
        let none = RecoveryFixtures.model(interrupted: 0)
        let sent = SentMessages()
        none.onSend = { sent.record($0) }
        none.resumeAllInterrupted()
        #expect(sent.all.isEmpty)
        #expect(none.toast == nil)
    }

    @Test func interruptedReadsAsItsOwnState() {
        #expect(NowCard.sentence(for: .interrupted) == "Interrupted by a restart")
        #expect(StatusMedallion.symbol(for: .interrupted) == "arrow.counterclockwise")
        #expect(StatusChip.style(for: .interrupted).label == "interrupted")
    }

    @Test func viewActionsReachTheModel() {
        let model = RecoveryFixtures.model(interrupted: 1)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let row = model.interruptedSessions[0]
        RecoveryRow(model: model, row: row).resume()
        #expect(sent.all == [.resumeSession(sessionId: row.id)])
        #expect(RecoveryBanner.title(count: 1) == "Recover 1 session")
        #expect(RecoveryBanner.title(count: 3) == "Recover 3 sessions")
    }

    @Test func commandsCopyToThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-test-" + UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        CopyableCommand(command: "sudo pmset -a womp 1", pasteboard: pasteboard).copy()
        #expect(pasteboard.string(forType: .string) == "sudo pmset -a womp 1")
    }

    @Test func eachStateHasItsLook() {
        #expect(ReadinessRow.style(for: .ok).label == "OK")
        #expect(ReadinessRow.style(for: .warning).label == "WARNING")
        #expect(ReadinessRow.style(for: .unknown).label == "UNKNOWN")
    }

    @Test func checkingFromTheCardFillsTheList() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let resilience = StudioResilience(
            url: root.paths.resilienceConfig, runtime: nil, agent: nil, executable: nil, loginItem: nil, loginService: nil)
        ReadinessCard(resilience: resilience).check()
        for _ in 0..<500 where resilience.readiness == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(resilience.readiness != nil)
    }
}

/// The recovery banner and the readiness checklist, dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct RecoverySnapshotTests {
    static let bannerSize = CGSize(width: 860, height: 420)
    static let checklistSize = CGSize(width: 620, height: 820)

    @Test func bannerWithMoreSessionsThanRows() {
        let model = RecoveryFixtures.model(interrupted: 6)
        assertAppearances(of: RecoveryBanner(model: model).frame(width: 860, height: 420, alignment: .top).background(Palette.canvas), size: Self.bannerSize, named: "recovery-banner")
    }

    @Test func bannerForOneSessionWhileDisconnected() {
        let model = RecoveryFixtures.model(interrupted: 1, connection: .reconnecting(attempt: 1))
        assertAppearances(of: RecoveryBanner(model: model).frame(width: 860, height: 220, alignment: .top).background(Palette.canvas), size: CGSize(width: 860, height: 220), named: "recovery-banner-one")
    }

    @Test func noBannerWithoutInterruptedSessions() {
        let model = RecoveryFixtures.model(interrupted: 0)
        let controller = NSHostingController(rootView: RecoveryBanner(model: model))
        #expect(renderPNG(controller, size: CGSize(width: 200, height: 50)) != nil)
    }

    @Test func windowWithTheBanner() {
        let model = RecoveryFixtures.model(interrupted: 3)
        model.show(.sessions)
        assertAppearances(of: RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true)), size: SnapshotSize.window, named: "recovery-window")
    }

    @Test func readinessChecklist() {
        let view = ReadinessChecklist(items: RecoveryFixtures.items, combinedFix: "sudo pmset -a sleep 0 autorestart 1")
            .padding(24)
            .frame(width: Self.checklistSize.width, height: Self.checklistSize.height, alignment: .top)
            .background(Palette.surface)
        assertAppearances(of: view, size: Self.checklistSize, named: "readiness-checklist")
    }

    @Test func studioCardsAfterACheckAndAFailedSave() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let resilience = StudioResilience(
            url: URL(fileURLWithPath: "/nonexistent-mc/resilience.json"),
            runtime: HostRuntime.fake(paths: root.paths, hookBinary: nil, runner: ReadinessRunner(), loginPath: nil, powerAssertions: NoPowerAssertions()),
            agent: nil, executable: nil, loginItem: nil, loginService: FakeLoginService(status: .requiresApproval))
        resilience.autoResume = true
        await resilience.checkReadiness()
        let view = VStack(spacing: 20) {
            StudioCard(resilience: resilience)
            ReadinessCard(resilience: resilience)
        }
        .padding(24)
        .frame(width: 620, height: 1_500, alignment: .top)
        .background(Palette.canvas)
        assertAppearances(of: view, size: CGSize(width: 620, height: 1_500), named: "studio-cards")
    }
}
