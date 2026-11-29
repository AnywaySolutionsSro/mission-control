import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Screens as the Claude Code TUI draws them (texts from 2.1.332), inside a dialog border.
enum DialogScreens {
    static func boxed(_ lines: [String]) -> String {
        let width = 72
        let body = lines.map { line in
            "│ " + line + String(repeating: " ", count: max(0, width - line.count)) + " │"
        }
        let edge = String(repeating: "─", count: width + 2)
        return (["╭" + edge + "╮"] + body + ["╰" + edge + "╯", ""]).joined(separator: "\n")
    }

    static func trust(selectingYes: Bool) -> String {
        boxed([
            "Accessing workspace:",
            "",
            "/Users/me/code/demo",
            "",
            "Quick safety check: Is this a project you created or one you trust?",
            "",
            selectingYes ? "  No, exit" : "❯ No, exit",
            selectingYes ? "❯ Yes, I trust this folder" : "  Yes, I trust this folder",
            "",
            "Enter to confirm · Esc to cancel",
        ])
    }

    static func bypass(selectingYes: Bool) -> String {
        boxed([
            "WARNING: Claude Code running in Bypass Permissions mode",
            "",
            "In Bypass Permissions mode, Claude Code will not ask for your approval before",
            "running potentially dangerous commands.",
            "",
            selectingYes ? "  1. No, exit" : "❯ 1. No, exit",
            selectingYes ? "❯ 2. Yes, I accept" : "  2. Yes, I accept",
        ])
    }

    static let chrome = boxed([
        "Claude in Chrome extension detected",
        "",
        "Turn browser tools off for future sessions with /chrome.",
    ])

    static func resume(selected: String) -> String {
        boxed([
            "Resume this conversation?",
            "This conversation has been inactive for 3 days and is 180k tokens long.",
            "",
            (selected == "Resume" ? "❯ " : "  ") + "1. Resume",
            (selected == "Start a new conversation" ? "❯ " : "  ") + "2. Start a new conversation",
        ])
    }

    static let working = "✻ Pondering… (12s · esc to interrupt)\n"
    static let prompt = "╭────╮\n│ >  │\n╰────╯\n  ? for shortcuts\n"
}

/// A runner whose `capture-pane` answers come from a list, one per capture (the last one
/// repeats); every other call succeeds unless `failing` matches it.
final class ScreenRunner: ProcessRunning, Sendable {
    private let state: Mutex<(screens: [ProcessResult], calls: [[String]])>
    private let failing: @Sendable ([String]) -> Bool

    init(_ screens: [String], failing: @escaping @Sendable ([String]) -> Bool = { _ in false }) {
        state = Mutex((screens.map { FakeProcessRunner.ok($0) }, []))
        self.failing = failing
    }

    init(results: [ProcessResult]) {
        state = Mutex((results, []))
        failing = { _ in false }
    }

    var calls: [[String]] { state.withLock { $0.calls } }

    /// The keys pressed, in order.
    var keys: [String] {
        calls.filter { $0.first == "send-keys" }.compactMap(\.last)
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let trimmed = Array(args.dropFirst(2))
        return state.withLock { state in
            state.calls.append(trimmed)
            if failing(trimmed) { return FakeProcessRunner.failure(1, "failed") }
            guard trimmed.first == "capture-pane" else { return FakeProcessRunner.ok() }
            return state.screens.count > 1 ? state.screens.removeFirst() : state.screens[0]
        }
    }

    func watcher() -> DialogWatcher {
        DialogWatcher(tmux: TmuxController(runner: self, tmux: tmuxURL, server: "mc-fake", sleep: { _ in }))
    }
}

extension DialogScreens {
    /// The trust dialog as 2.1.332 really draws it (live test): no border, no option numbers.
    static func bareTrust(selectingYes: Bool) -> String {
        [
            " Accessing workspace:",
            "",
            " /Users/me/code/demo",
            "",
            " Quick safety check: Is this a project you created or one you trust?",
            "",
            selectingYes ? "   No, exit" : " ❯ No, exit",
            selectingYes ? " ❯ Yes, I trust this folder" : "   Yes, I trust this folder",
            "",
            " Enter to confirm · Esc to cancel",
            "",
        ].joined(separator: "\n")
    }

    /// A permission prompt hooks did not cover: a real dialog the host does not know.
    static let permission = boxed(["Do you want to proceed?", "❯ 1. Yes", "  2. Yes, and don't ask again", "  3. No"])
}

extension DialogWatcher.Permit {
    /// A session that just started in rules mode, and one that started in bypass mode.
    static let launch = DialogWatcher.Permit(launching: true, bypass: false)
    static let bypassLaunch = DialogWatcher.Permit(launching: true, bypass: true)
}

@Suite struct DialogWatcherTests {
    // MARK: The trust dialog is the user's (R1 H4-1)

    @Test(arguments: [DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true), DialogScreens.bareTrust(selectingYes: false)])
    func theTrustDialogIsNeverAnsweredByTheHost(screen: String) async {
        for permit in [DialogWatcher.Permit.none, .launch, .bypassLaunch] {
            let runner = ScreenRunner([screen])
            #expect(await runner.watcher().check(name: "s1", permit: permit) == .awaitsUser("trust-folder"))
            // It looked, and pressed nothing.
            #expect(runner.calls == [["capture-pane", "-p", "-t", "=s1:"]])
        }
    }

    @Test func theUsersYesMovesToYesThenConfirms() async {
        for screens in [
            [DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true)],
            [DialogScreens.bareTrust(selectingYes: false), DialogScreens.bareTrust(selectingYes: true)],
        ] {
            let runner = ScreenRunner(screens)
            #expect(await runner.watcher().answerTrust(name: "s1", trust: true) == .answered("trust-folder"))
            #expect(runner.calls == [
                ["capture-pane", "-p", "-t", "=s1:"],
                ["send-keys", "-t", "=s1:", "Down"],
                ["capture-pane", "-p", "-t", "=s1:"],
                ["send-keys", "-t", "=s1:", "Enter"],
            ])
        }
    }

    @Test func theUsersNoConfirmsTheFocusedExit() async {
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false)])
        #expect(await runner.watcher().answerTrust(name: "s1", trust: false) == .answered("trust-folder"))
        #expect(runner.keys == ["Enter"])
    }

    @Test func theUsersAnswerIsNotTypedOnAnyOtherScreen() async {
        // The dialog went away (answered in the terminal), or something else is asking.
        let cases: [(String, DialogWatcher.Outcome)] = [
            (DialogScreens.working, .busy), (DialogScreens.prompt, .busy), (DialogScreens.permission, .unrecognised),
            (DialogScreens.bypass(selectingYes: false), .unrecognised), ("", .unrecognised),
            // The agent prints the dialog's words while it works: still busy, never answered.
            (DialogScreens.trust(selectingYes: true) + DialogScreens.working, .busy),
        ]
        for (screen, outcome) in cases {
            for trust in [true, false] {
                let runner = ScreenRunner([screen])
                #expect(await runner.watcher().answerTrust(name: "s1", trust: trust) == outcome)
                #expect(runner.keys.isEmpty)
            }
        }
        let failed = ScreenRunner(results: [FakeProcessRunner.failure(1, "can't find pane")])
        #expect(await failed.watcher().answerTrust(name: "s1", trust: true) == .failed)
    }

    // MARK: Launch dialogs

    /// A permit that allows answering for its first `allowed` asks, then no more: the
    /// agent ran (a hook came) while the dialog was being answered.
    static func withdrawn(after allowed: Int, bypass: Bool = true) -> @Sendable () async -> DialogWatcher.Permit {
        let asks = Mutex(0)
        return {
            let ask = asks.withLock { count in
                count += 1
                return count
            }
            return DialogWatcher.Permit(launching: ask <= allowed, bypass: bypass)
        }
    }

    /// R1 H4-2: the permit is asked again before every key, so the agent running between
    /// two keys stops the answer there.
    @Test func aPermitWithdrawnBetweenKeysStopsTheAnswer() async {
        // Allowed when the dialog was recognised, gone before its only key.
        let chrome = ScreenRunner([DialogScreens.chrome])
        #expect(await chrome.watcher().check(name: "s1", permit: Self.withdrawn(after: 1)) == .unrecognised)
        #expect(chrome.keys.isEmpty)
        // Down went out, Enter does not.
        let bypass = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
        #expect(await bypass.watcher().check(name: "s1", permit: Self.withdrawn(after: 2)) == .unrecognised)
        #expect(bypass.keys == ["Down"])
        // Allowed throughout: answered as before.
        let allowed = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
        #expect(await allowed.watcher().check(name: "s1", permit: Self.withdrawn(after: 3)) == .answered("bypass-permissions"))
        #expect(allowed.keys == ["Down", "Enter"])
    }

    @Test func theBypassConfirmationIsAcceptedOnlyInABypassSession() async {
        let runner = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .answered("bypass-permissions"))
        #expect(runner.keys == ["Down", "Enter"])
        // A session the user did not start in bypass mode shows it anyway: nobody accepts.
        for permit in [DialogWatcher.Permit.launch, .none, DialogWatcher.Permit(launching: false, bypass: true)] {
            let other = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
            #expect(await other.watcher().check(name: "s1", permit: permit) == .unrecognised)
            #expect(other.keys.isEmpty)
        }
    }

    @Test func theChromeDialogKeepsBrowserToolsOff() async {
        let runner = ScreenRunner([DialogScreens.chrome])
        #expect(await runner.watcher().check(name: "s1", permit: .launch) == .answered("chrome-extension"))
        #expect(runner.keys == ["Escape"])
    }

    @Test func theResumePromptResumes() async {
        let runner = ScreenRunner([DialogScreens.resume(selected: "Resume")])
        #expect(await runner.watcher().check(name: "s1", permit: .launch) == .answered("resume-conversation"))
        #expect(runner.keys == ["Enter"])
    }

    @Test func aResumePromptOnTheOtherOptionMovesFirst() async {
        let runner = ScreenRunner([
            DialogScreens.resume(selected: "Start a new conversation"), DialogScreens.resume(selected: "Resume"),
        ])
        #expect(await runner.watcher().check(name: "s1", permit: .launch) == .answered("resume-conversation"))
        #expect(runner.keys == ["Down", "Enter"])
    }

    // MARK: What an agent prints is not a dialog (R1 H4-2)

    @Test(arguments: [DialogScreens.chrome, DialogScreens.resume(selected: "Resume"), DialogScreens.bypass(selectingYes: true)])
    func onceTheAgentHasRunNoDialogIsAnswered(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1", permit: .none) == .unrecognised)
        #expect(await runner.watcher().check(name: "s1", permit: DialogWatcher.Permit(launching: false, bypass: true)) == .unrecognised)
        #expect(runner.keys.isEmpty)
    }

    @Test(arguments: [DialogScreens.working, DialogScreens.prompt])
    func aBusyScreenGetsNoKeys(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .busy)
        #expect(runner.keys.isEmpty)
    }

    /// The review's attack: the agent prints a dialog's exact lines while it works.
    @Test(arguments: [
        "Claude in Chrome extension detected\n" + DialogScreens.working,
        DialogScreens.chrome + DialogScreens.working,
        DialogScreens.bypass(selectingYes: true) + DialogScreens.prompt,
        DialogScreens.resume(selected: "Resume") + "\n✻ Running… (3s · esc to interrupt)\n",
        "Accessing workspace:\n❯ Yes, I trust this folder\n" + DialogScreens.working,
    ])
    func dialogTextOnAWorkingScreenIsBusyBeforeAnythingElse(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .busy)
        #expect(runner.calls == [["capture-pane", "-p", "-t", "=s1:"]])
    }

    /// Forged dialog lines above a real dialog (which has no busy footer): the host must
    /// not move the real dialog's selection, let alone confirm it.
    @Test func forgedLinesAboveARealDialogMoveNothing() async {
        let forgedBypass = "WARNING: Claude Code running in Bypass Permissions mode\n\nYes, I accept\n\n"
        let forgedWithPointer = "WARNING: Claude Code running in Bypass Permissions mode\n❯ Yes, I accept\n\n"
        let forgedResume = "Resume this conversation?\nResume\nStart a new conversation\n\n"
        for forged in [forgedBypass, forgedWithPointer, forgedResume] {
            let runner = ScreenRunner([forged + DialogScreens.permission])
            #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
            #expect(runner.keys.isEmpty, "\(forged.debugDescription)")
        }
        // Far above the bottom of the pane it is not a dialog at all.
        let far = "Claude in Chrome extension detected\n" + String(repeating: "output\n", count: DialogTable.maxDialogLines)
        let runner = ScreenRunner([far + DialogScreens.permission])
        #expect(await runner.watcher().check(name: "s1", permit: .launch) == .unrecognised)
        #expect(runner.keys.isEmpty)
        // A real dialog whose own text the pane repeats higher up is still recognised.
        let repeated = ScreenRunner(["Resume this conversation?\n\n" + DialogScreens.resume(selected: "Resume")])
        #expect(await repeated.watcher().check(name: "s1", permit: .launch) == .answered("resume-conversation"))
    }

    @Test(arguments: [
        "",
        "Some new dialog\n❯ Yes\n  No\n",
        // Marker text, but not a whole line: never matched as a substring.
        DialogScreens.boxed(["WARNING: Claude Code running in Bypass Permissions mode!", "❯ No, exit", "  Yes, I accept please"]),
        DialogScreens.boxed(["Yes, I accept"]),
        DialogScreens.permission,
    ])
    func anUnknownScreenGetsNoKeys(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(runner.calls == [["capture-pane", "-p", "-t", "=s1:"]])
    }

    @Test func aScreenThatChangesUnderTheMoveIsLeftAlone() async {
        let runner = ScreenRunner([DialogScreens.bypass(selectingYes: false), "something else\n"])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(runner.keys == ["Down"])
    }

    @Test func noSelectionOrTwoSelectionsMeansNoEnter() async {
        let title = "WARNING: Claude Code running in Bypass Permissions mode"
        let none = ScreenRunner([DialogScreens.boxed([title, "  No, exit", "  Yes, I accept"])])
        #expect(await none.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(none.keys.isEmpty)
        let two = ScreenRunner([DialogScreens.boxed([title, "❯ No, exit", "❯ Yes, I accept"])])
        #expect(await two.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(two.keys.isEmpty)
        // The wanted option is on the screen, but not in the list the selection is in.
        let apart = ScreenRunner([DialogScreens.boxed([title, "Yes, I accept", "", "❯ No, exit", "  Something else"])])
        #expect(await apart.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(apart.keys.isEmpty)
    }

    @Test func anOptionThatNeverComesUpIsGivenUpOn() async {
        let runner = ScreenRunner([DialogScreens.bypass(selectingYes: false)])
        #expect(await runner.watcher().check(name: "s1", permit: .bypassLaunch) == .unrecognised)
        #expect(runner.keys == Array(repeating: "Down", count: DialogWatcher.maxMoves))
    }

    @Test func theWatcherWaitsForTheRedrawAfterEachMove() async {
        let sleeps = Mutex<[Duration]>([])
        let runner = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
        let watcher = DialogWatcher(tmux: TmuxController(
            runner: runner, tmux: tmuxURL, server: "mc-fake", sleep: { duration in sleeps.withLock { $0.append(duration) } }))
        _ = await watcher.check(name: "s1", permit: .bypassLaunch)
        #expect(sleeps.withLock { $0 } == [DialogWatcher.settle])
    }

    @Test func captureFailuresAreTolerated() async {
        let failed = ScreenRunner(results: [FakeProcessRunner.failure(1, "can't find pane")])
        #expect(await failed.watcher().check(name: "s1", permit: .launch) == .failed)
        let garbled = ScreenRunner(results: [ProcessResult(status: 0, stdout: Data([0xFF, 0xFE]), stderr: Data())])
        #expect(await garbled.watcher().check(name: "s1", permit: .launch) == .failed)
        #expect(await failed.watcher().check(name: "bad name", permit: .launch) == .failed)
    }

    @Test func aKeyThatCannotBeSentFails() async {
        let runner = ScreenRunner([DialogScreens.chrome]) { $0.first == "send-keys" }
        #expect(await runner.watcher().check(name: "s1", permit: .launch) == .failed)
    }

    @Test func aDialogAnswerAndAUserSendDoNotInterleave() async throws {
        let gate = Gate()
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true)])
        let tmux = TmuxController(runner: runner, tmux: tmuxURL, server: "mc-fake", sleep: { _ in await gate.wait() })
        let answer = Task { await DialogWatcher(tmux: tmux).answerTrust(name: "s1", trust: true) }
        #expect(await eventually { runner.keys == ["Down"] })
        let send = Task { try await tmux.sendText(name: "s1", text: "hello") }
        try await Task.sleep(for: .milliseconds(30))
        #expect(runner.keys == ["Down"])
        await gate.open()
        #expect(await answer.value == .answered("trust-folder"))
        try await send.value
        #expect(runner.keys == ["Down", "Enter", "hello", "Enter"])
    }

    // MARK: Codex: read, never typed into (V1 M5)

    @Test func aCodexDialogIsOnlyEverRead() async {
        let folder = "Folder access\n\n  Trust this folder?\n  Your trust decision will be saved.\n› 1. Trust and continue\n  2. Back to Agent Command Center\n"
        let hooks = "Hooks need review\n  19 hooks are new or changed\n› 1. Review\n  2. Trust all and continue\n  3. Continue without trusting\n"
        let cases: [(String, CodexDialog?)] = [(folder, .folderTrust), (hooks, .hookReview), ("› Ask Codex to do anything\n", nil), ("", nil)]
        for (screen, dialog) in cases {
            let runner = ScreenRunner([screen])
            #expect(await runner.watcher().codexDialog(name: "s1") == dialog)
            #expect(runner.calls == [["capture-pane", "-p", "-t", "=s1:"]])
        }
        let failed = ScreenRunner(results: [FakeProcessRunner.failure(1, "can't find pane")])
        #expect(await failed.watcher().codexDialog(name: "s1") == nil)
        #expect(await failed.watcher().codexDialog(name: "bad name") == nil)
    }
}

/// R1 L1-1: the host types a command only into a pane that shows its agent's prompt.
@Suite struct IdlePromptTests {
    static let claudeIdle = "╭────╮\n│ ❯  │\n╰────╯\n  ⏸ manual mode on · ← for agents\n"

    @Test(arguments: [
        claudeIdle,
        "❯ \n  ⏵⏵ accept edits on (shift+tab to cycle)\n",
        "❯ \n  ⏵⏵ bypass permissions on (shift+tab to cycle)\n",
        "❯ \n  ⏸ plan mode on (shift+tab to cycle)\n",
        "❯ \n  ⏵⏵ auto mode on (shift+tab to cycle)\n",
        "❯ \n  ⏵⏵ don't ask on (shift+tab to cycle)\n",
        DialogScreens.prompt,
        "❯ commit these changes\n  ◐ medium · /effort\n",
    ])
    func claudeAtItsPromptMayBeTypedInto(screen: String) {
        #expect(IdlePrompt.isShowing(screen, agent: .claude))
    }

    @Test(arguments: [
        "",
        "Loading…\n",
        DialogScreens.working,
        "✻ Pondering…\n  ⏸ manual mode on · esc to interrupt · ctrl+t to hide tasks\n",
        // A dialog nobody recognised: the review's case, where Enter would confirm its focused option.
        DialogScreens.permission,
        DialogScreens.permission + "  ⏸ manual mode on\n",
        "Allow the MCP server \"db\"?\n❯ 1. Allow\n  2. Deny\n",
        DialogScreens.trust(selectingYes: false),
        DialogScreens.bareTrust(selectingYes: true) + "  ⏸ manual mode on\n",
        DialogScreens.bypass(selectingYes: true),
        DialogScreens.chrome,
        DialogScreens.resume(selected: "Resume"),
        // The effort slider is open: its footer is gone.
        "Effort\n  ←/→ to adjust · s to use this session only · Enter to save · Esc to cancel\n",
    ])
    func anyOtherClaudeScreenIsNotTypedInto(screen: String) {
        #expect(!IdlePrompt.isShowing(screen, agent: .claude))
    }

    @Test func codexIsAtItsPromptOnlyWithItsComposerAndNoDialog() {
        #expect(IdlePrompt.isShowing("  Worked for 12s • 14:02\n\n› Ask Codex to do anything\n\n  gpt-5.5 high · ~/code/demo\n", agent: .codex))
        let refused = [
            "", "• Working (12s • esc to interrupt)\n› Ask Codex to do anything\n",
            "Trust this folder?\n› 1. Trust and continue\n  2. Back to Agent Command Center\n",
            "Hooks need review\n› Review\n", "Allow command?\n› 1. Yes\n  2. No\n", "› one\n› two\n", "no composer here\n",
        ]
        for screen in refused { #expect(!IdlePrompt.isShowing(screen, agent: .codex), "\(screen.debugDescription)") }
    }

    @Test func aCommandIsTypedOnlyWhenTheScreenIsReady() async throws {
        let ready = ScreenRunner([Self.claudeIdle])
        let tmux = TmuxController(runner: ready, tmux: tmuxURL, server: "mc-fake", sleep: { _ in })
        try await tmux.sendCommand(name: "s1", text: "/restart") { IdlePrompt.isShowing($0, agent: .claude) }
        #expect(ready.calls == [
            ["capture-pane", "-p", "-t", "=s1:"],
            ["send-keys", "-t", "=s1:", "-l", "--", "/restart"],
            ["send-keys", "-t", "=s1:", "Enter"],
        ])
        // On a dialog: the screen is read, and nothing is typed, least of all Enter.
        let dialog = ScreenRunner([DialogScreens.permission])
        let other = TmuxController(runner: dialog, tmux: tmuxURL, server: "mc-fake", sleep: { _ in })
        await #expect(throws: TmuxError.screenNotReady) {
            try await other.sendCommand(name: "s1", text: "/restart") { IdlePrompt.isShowing($0, agent: .claude) }
        }
        #expect(dialog.calls == [["capture-pane", "-p", "-t", "=s1:"]])
    }
}

@Suite struct DialogTableTests {
    @Test func theTableIsVersionedAndItsIdsAreUnique() {
        #expect(DialogTable.version == "claude-code 2.1.332")
        let ids = DialogTable.patterns.map(\.id)
        #expect(ids == ["trust-folder", "bypass-permissions", "chrome-extension", "resume-conversation"])
        #expect(Set(ids).count == ids.count)
        #expect(DialogTable.patterns.allSatisfy { !$0.markers.isEmpty })
        // Who may answer each: the trust question is the user's alone.
        #expect(DialogTable.patterns.map(\.answeredBy) == [.user, .hostInBypassSessions, .host, .host])
        #expect(DialogTable.trustFolder == DialogTable.patterns[0])
    }

    @Test func aDialogIsTheLastThingOnThePane() {
        let pattern = DialogTable.patterns[3]
        let screen = PaneScreen("old output\nResume this conversation?\nnot it\n\n" + DialogScreens.resume(selected: "Resume") + "\n\n")
        let dialog = screen.dialog(pattern)
        // From the last title down to the last line that is not blank.
        #expect(dialog?.lines.first?.text == "Resume this conversation?")
        #expect(dialog?.lines.last?.text == "Start a new conversation")
        #expect(dialog?.lines.count == 5)
        #expect(dialog?.selection == "Resume")
        #expect(dialog?.options == ["Resume", "Start a new conversation"])
        // Too long from title to bottom, a marker missing, or no title at all: no dialog.
        let long = "Resume this conversation?\n" + String(repeating: "x\n", count: DialogTable.maxDialogLines - 1) + "Start a new conversation\n"
        #expect(PaneScreen(long).dialog(pattern) == nil)
        let fits = "Resume this conversation?\n" + String(repeating: "x\n", count: DialogTable.maxDialogLines - 2) + "Start a new conversation\n"
        #expect(PaneScreen(fits).dialog(pattern) != nil)
        #expect(PaneScreen("Resume this conversation?\n❯ Resume\n").dialog(pattern) == nil)
        #expect(PaneScreen("Start a new conversation\n").dialog(pattern) == nil)
        #expect(PaneScreen("\n\n").dialog(pattern) == nil)
        #expect(PaneScreen("x").dialog(DialogPattern(id: "empty", markers: [], action: .press([]), answeredBy: .host)) == nil)
    }

    @Test func optionsAreTheUnbrokenListAroundTheSelection() {
        #expect(PaneScreen("title\n\n  a\n❯ b\n  c\n\nhint\n").options == ["a", "b", "c"])
        #expect(PaneScreen("❯ only\n").options == ["only"])
        #expect(PaneScreen("a\nb\n").options.isEmpty)
        #expect(PaneScreen("❯ a\n❯ b\n").options.isEmpty)
        // Codex marks its selection with another pointer.
        #expect(PaneScreen("› 1. Trust and continue\n  2. Back\n").selection == "Trust and continue")
    }

    @Test func eachScreenMatchesItsOwnPatternOnly() {
        let screens = [
            "trust-folder": DialogScreens.trust(selectingYes: false),
            "bypass-permissions": DialogScreens.bypass(selectingYes: false),
            "chrome-extension": DialogScreens.chrome,
            "resume-conversation": DialogScreens.resume(selected: "Resume"),
        ]
        for (id, screen) in screens {
            let matched = DialogTable.patterns.filter(PaneScreen(screen).matches).map(\.id)
            #expect(matched == [id])
        }
        for screen in [DialogScreens.working, DialogScreens.prompt] {
            #expect(DialogTable.patterns.filter(PaneScreen(screen).matches).isEmpty)
        }
    }

    @Test(arguments: [
        ("│ ❯ 2. Yes, I accept      │", "Yes, I accept", true),
        ("   Yes, I trust this folder", "Yes, I trust this folder", false),
        ("╭─── Accessing workspace: ───╮", "Accessing workspace:", false),
        ("❯No, exit", "No, exit", true),
        ("12. Resume", "Resume", false),
        ("2.Resume", "2.Resume", false),
        ("3 Resume", "3 Resume", false),
        ("2026 plans", "2026 plans", false),
        ("│        │", "", false),
        ("", "", false),
    ])
    func linesAreNormalised(line: String, text: String, selected: Bool) {
        let normalised = PaneScreen.normalise(line)
        #expect(normalised.text == text && normalised.selected == selected)
        #expect(PaneScreen.normalise("│ ❯ 2. Yes, I accept │").numbered)
        #expect(PaneScreen.normalise("12. Resume").numbered)
        #expect(!PaneScreen.normalise("❯ Resume").numbered)
        #expect(!PaneScreen.normalise("2026 plans").numbered)
    }
}
