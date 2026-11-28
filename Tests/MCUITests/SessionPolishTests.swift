import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The one rail (session tiles in the sidebar), the header's list toggle, ⌘E twice to end
/// a session, and the session view's small interactions.
@MainActor
@Suite(.snapshots(record: .missing))
struct SessionPolishTests {
    let sent = SentMessages()
    let clock = ManualClock()

    static let sessions: [SessionRowModel] = [
        NowFixtures.row("s-7f3a", project: "atelier", status: .working),
        NowFixtures.row("s-21c9", project: "mission-control", status: .waitingOnMe, agent: .codex),
    ]

    func makeModel(open id: String = "s-9b10") -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: Fixtures.now, clock: { clock.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.show(.sessions)
        model.select(session: id)
        model.apply(.timeline(sessionId: id, items: TimelineFixtures.withPlan, reset: true))
        return model
    }

    /// The sessions retired so far (opening a session also asks for its timeline).
    var retired: [ClientMessage] {
        sent.all.filter { if case .retire = $0 { true } else { false } }
    }

    func commandE(_ model: AppModel) -> Bool {
        model.handle(KeyInput(key: "e", modifiers: .command))
    }

    // MARK: List toggle

    @Test func theHeaderTogglesTheList() {
        let model = makeModel()
        #expect(!model.isSessionListShown)
        SessionListToggle(isListShown: false, onToggle: model.toggleSessionList).toggle()
        #expect(model.isSessionListShown)
        model.toggleSessionList()
        #expect(!model.isSessionListShown)
        #expect(SessionListToggle.title(isListShown: false) == "Show all sessions")
        #expect(SessionListToggle.title(isListShown: true) == "Hide the sessions list")
    }

    // MARK: ⌘E

    @Test func commandEMapsToEndSession() {
        #expect(KeyMap.intent(for: KeyInput(key: "e", modifiers: .command)) == .endSession)
        #expect(KeyMap.intent(for: KeyInput(key: "e", modifiers: [])) == nil)
    }

    @Test func oneCommandEOnlyAsksAndASecondEnds() {
        let model = makeModel()
        #expect(commandE(model))
        #expect(model.endingSessionId == "s-9b10")
        #expect(model.isEndArmed)
        #expect(retired.isEmpty)
        #expect(commandE(model))
        #expect(retired == [.retire(sessionId: "s-9b10")])
        #expect(model.endingSessionId == nil)
    }

    @Test func commandEWorksBesideTheTerminal() {
        let model = makeModel()
        model.sessionPane = .terminal
        #expect(model.showsLiveTerminal)
        #expect(commandE(model))
        #expect(commandE(model))
        #expect(retired == [.retire(sessionId: "s-9b10")])
    }

    @Test func escapeAndSwitchingCancelTheFirstPress() {
        let model = makeModel()
        #expect(commandE(model))
        #expect(model.handle(KeyInput(key: KeyEquivalent.escape.character, modifiers: [])))
        #expect(model.endingSessionId == nil)
        #expect(commandE(model))
        model.select(session: "s-7f3a")
        #expect(model.endingSessionId == nil)
        // The next press on the new session only asks again.
        #expect(commandE(model))
        #expect(model.endingSessionId == "s-7f3a")
        #expect(retired.isEmpty)
    }

    @Test func aStaleFirstPressOnlyAsksAgain() {
        let model = makeModel()
        #expect(commandE(model))
        clock.now = clock.now.addingTimeInterval(AppModel.endConfirmWindow + 1)
        #expect(!model.isEndArmed)
        #expect(commandE(model))
        #expect(retired.isEmpty)
        #expect(model.endingSessionId == "s-9b10")
        #expect(model.isEndArmed)
    }

    @Test func commandENeedsAnOpenSession() {
        let model = makeModel()
        model.show(.inbox)
        #expect(!commandE(model))
        #expect(model.endingSessionId == nil)
        #expect(!model.isEndArmed)
    }

    @Test func theConfirmationExpires() async {
        let model = makeModel()
        await model.expireEndConfirmation(after: .zero)
        #expect(model.endingSessionId == nil)
        model.requestEndSelected()
        await model.expireEndConfirmation(after: .milliseconds(1))
        #expect(model.endingSessionId == nil)
        #expect(retired.isEmpty)
    }

    @Test func anExpiryKeepsANewerConfirmation() async {
        let model = makeModel()
        model.requestEndSelected()
        let expiry = Task { await model.expireEndConfirmation(after: .milliseconds(50)) }
        await Task.yield()
        model.select(session: "s-7f3a")
        model.requestEndSelected()
        await expiry.value
        #expect(model.endingSessionId == "s-7f3a")
    }

    @Test func aCancelledExpiryChangesNothing() async {
        let model = makeModel()
        model.requestEndSelected()
        let expiry = Task { await model.expireEndConfirmation(after: .seconds(30)) }
        expiry.cancel()
        await expiry.value
        #expect(model.endingSessionId == "s-9b10")
    }

    @Test func armedByCommandE() {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        #expect(model.perform(.endSession))
        #expect(SessionHeader.endHint == "Press ⌘E again to end")
        assertAppearances(
            of: RootView(model: model, terminalHost: SessionViewSnapshotTests.studio),
            size: SnapshotSize.window,
            named: "end-armed"
        )
    }

    /// The larger laptop window (1512×945): every layer on the one reading column.
    @Test func wideWindow() {
        let model = SessionViewSnapshotTests.open("s-7f3a", items: SessionViewSnapshotTests.planAndTools)
        assertAppearances(
            of: SessionViewSnapshotTests.window(model),
            size: CGSize(width: 1512, height: 945),
            named: "session-wide"
        )
    }

    // MARK: Interactions

    @Test func interactionValues() {
        #expect(Interaction.pressedScale(true) < 1)
        #expect(Interaction.pressedScale(false) == 1)
        #expect(Interaction.hoverStroke(rest: .clear, ink: Palette.accent, isHovered: true) == Palette.accent.opacity(0.4))
        #expect(Interaction.hoverStroke(rest: .clear, ink: Palette.accent, isHovered: false) == .clear)
        #expect(Interaction.focusRing(isFocused: true, rest: .clear) == Palette.accent.opacity(0.7))
        #expect(Interaction.iconFill(isOn: true, isHovered: false) == Palette.neutralSoft)
        #expect(Interaction.iconFill(isOn: false, isHovered: true) == Palette.neutralSoft)
        #expect(Interaction.iconFill(isOn: false, isHovered: false) == .clear)
        #expect(Interaction.iconInk(isOn: true, isHovered: false) == Palette.accent)
        #expect(Interaction.iconInk(isOn: false, isHovered: true) == Palette.textPrimary)
        #expect(Interaction.iconInk(isOn: false, isHovered: false) == Palette.textSecondary)
        #expect(Interaction.rowAnimation(reduceMotion: true) == nil)
        #expect(Interaction.rowAnimation(reduceMotion: false) != nil)
        _ = Interaction.rowTransition(reduceMotion: true)
        _ = Interaction.rowTransition(reduceMotion: false)
    }

    @Test func copyPutsTheTextOnThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-polish-tests"))
        CopyButton(text: "Ship it", pasteboard: pasteboard).copy()
        #expect(pasteboard.string(forType: .string) == "Ship it")
        pasteboard.releaseGlobally()
    }

    /// Bubbles and capsules hovered: the copy buttons on the bubbles' inner corners.
    @Test func hoveredBubbles() {
        let view = Canvas(alignment: .top) {
            VStack(alignment: .leading, spacing: ConversationList.rowSpacing) {
                UserBubble(text: "Fix the CLS regressions on /pricing.", at: Fixtures.now)
                TimelineRowView(row: TimelineFixtures.rows(TimelineFixtures.toolHeavy)[2])
                AssistantBubble(text: "Done: CLS drops from 0.31 to 0.04.", at: Fixtures.now, agentName: "Claude")
            }
            .padding(.top, Metrics.sm)
        }
        .environment(\.hoverPreview, true)
        assertAppearances(of: view, size: CGSize(width: 720, height: 280), named: "hovered")
    }
}
