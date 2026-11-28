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

@Suite struct DialogWatcherTests {
    @Test func theTrustDialogMovesToYesThenConfirms() async {
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true)])
        #expect(await runner.watcher().check(name: "s1") == .answered("trust-folder"))
        #expect(runner.calls == [
            ["capture-pane", "-p", "-t", "=s1:"],
            ["send-keys", "-t", "=s1:", "Down"],
            ["capture-pane", "-p", "-t", "=s1:"],
            ["send-keys", "-t", "=s1:", "Enter"],
        ])
    }

    @Test func theBypassConfirmationAccepts() async {
        let runner = ScreenRunner([DialogScreens.bypass(selectingYes: false), DialogScreens.bypass(selectingYes: true)])
        #expect(await runner.watcher().check(name: "s1") == .answered("bypass-permissions"))
        #expect(runner.keys == ["Down", "Enter"])
    }

    @Test func theChromeDialogKeepsBrowserToolsOff() async {
        let runner = ScreenRunner([DialogScreens.chrome])
        #expect(await runner.watcher().check(name: "s1") == .answered("chrome-extension"))
        #expect(runner.keys == ["Escape"])
    }

    @Test func theResumePromptResumes() async {
        let runner = ScreenRunner([DialogScreens.resume(selected: "Resume")])
        #expect(await runner.watcher().check(name: "s1") == .answered("resume-conversation"))
        #expect(runner.keys == ["Enter"])
    }

    @Test func aResumePromptOnTheOtherOptionMovesFirst() async {
        let runner = ScreenRunner([
            DialogScreens.resume(selected: "Start a new conversation"), DialogScreens.resume(selected: "Resume"),
        ])
        #expect(await runner.watcher().check(name: "s1") == .answered("resume-conversation"))
        #expect(runner.keys == ["Down", "Enter"])
    }

    @Test(arguments: [DialogScreens.working, DialogScreens.prompt])
    func aBusyScreenGetsNoKeys(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1") == .busy)
        #expect(runner.keys.isEmpty)
    }

    @Test(arguments: [
        "",
        "Some new dialog\n❯ Yes\n  No\n",
        // Marker text, but not a whole line: never matched as a substring.
        DialogScreens.boxed(["Accessing workspace: /tmp", "❯ No, exit", "  Yes, I trust this folder please"]),
        DialogScreens.boxed(["Yes, I trust this folder"]),
    ])
    func anUnknownScreenGetsNoKeys(screen: String) async {
        let runner = ScreenRunner([screen])
        #expect(await runner.watcher().check(name: "s1") == .unrecognised)
        #expect(runner.calls == [["capture-pane", "-p", "-t", "=s1:"]])
    }

    @Test func aScreenThatChangesUnderTheMoveIsLeftAlone() async {
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false), "something else\n"])
        #expect(await runner.watcher().check(name: "s1") == .unrecognised)
        #expect(runner.keys == ["Down"])
    }

    @Test func noSelectionOrTwoSelectionsMeansNoEnter() async {
        let none = ScreenRunner([DialogScreens.boxed(["Accessing workspace:", "  No, exit", "  Yes, I trust this folder"])])
        #expect(await none.watcher().check(name: "s1") == .unrecognised)
        #expect(none.keys.isEmpty)
        let two = ScreenRunner([DialogScreens.boxed(["Accessing workspace:", "❯ No, exit", "❯ Yes, I trust this folder"])])
        #expect(await two.watcher().check(name: "s1") == .unrecognised)
        #expect(two.keys.isEmpty)
    }

    @Test func anOptionThatNeverComesUpIsGivenUpOn() async {
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false)])
        #expect(await runner.watcher().check(name: "s1") == .unrecognised)
        #expect(runner.keys == Array(repeating: "Down", count: DialogWatcher.maxMoves))
    }

    @Test func theWatcherWaitsForTheRedrawAfterEachMove() async {
        let sleeps = Mutex<[Duration]>([])
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true)])
        let watcher = DialogWatcher(tmux: TmuxController(
            runner: runner, tmux: tmuxURL, server: "mc-fake", sleep: { duration in sleeps.withLock { $0.append(duration) } }))
        _ = await watcher.check(name: "s1")
        #expect(sleeps.withLock { $0 } == [DialogWatcher.settle])
    }

    @Test func captureFailuresAreTolerated() async {
        let failed = ScreenRunner(results: [FakeProcessRunner.failure(1, "can't find pane")])
        #expect(await failed.watcher().check(name: "s1") == .failed)
        let garbled = ScreenRunner(results: [ProcessResult(status: 0, stdout: Data([0xFF, 0xFE]), stderr: Data())])
        #expect(await garbled.watcher().check(name: "s1") == .failed)
        #expect(await failed.watcher().check(name: "bad name") == .failed)
    }

    @Test func aKeyThatCannotBeSentFails() async {
        let runner = ScreenRunner([DialogScreens.chrome]) { $0.first == "send-keys" }
        #expect(await runner.watcher().check(name: "s1") == .failed)
    }

    @Test func aDialogAnswerAndAUserSendDoNotInterleave() async throws {
        let gate = Gate()
        let runner = ScreenRunner([DialogScreens.trust(selectingYes: false), DialogScreens.trust(selectingYes: true)])
        let tmux = TmuxController(runner: runner, tmux: tmuxURL, server: "mc-fake", sleep: { _ in await gate.wait() })
        let answer = Task { await DialogWatcher(tmux: tmux).check(name: "s1") }
        #expect(await eventually { runner.keys == ["Down"] })
        let send = Task { try await tmux.sendText(name: "s1", text: "hello") }
        try await Task.sleep(for: .milliseconds(30))
        #expect(runner.keys == ["Down"])
        await gate.open()
        #expect(await answer.value == .answered("trust-folder"))
        try await send.value
        #expect(runner.keys == ["Down", "Enter", "hello", "Enter"])
    }
}

@Suite struct DialogTableTests {
    @Test func theTableIsVersionedAndItsIdsAreUnique() {
        #expect(DialogTable.version == "claude-code 2.1.332")
        let ids = DialogTable.patterns.map(\.id)
        #expect(ids == ["trust-folder", "bypass-permissions", "chrome-extension", "resume-conversation"])
        #expect(Set(ids).count == ids.count)
        #expect(DialogTable.patterns.allSatisfy { !$0.markers.isEmpty })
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
        #expect(PaneScreen.normalise(line) == PaneScreen.Line(text: text, selected: selected))
    }
}
