import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Records tmux calls (without `-L <server>`), their stdin, and sleeps, in one sequence.
final class InputRecorder: ProcessRunning, Sendable {
    enum Entry: Equatable {
        case call([String], stdin: String?)
        case sleep(Duration)
    }

    private let state = Mutex<[Entry]>([])
    private let respond: @Sendable ([String]) async -> ProcessResult

    init(respond: @escaping @Sendable ([String]) async -> ProcessResult = { _ in FakeProcessRunner.ok() }) {
        self.respond = respond
    }

    var entries: [Entry] { state.withLock { $0 } }

    var calls: [[String]] {
        entries.compactMap { if case .call(let args, _) = $0 { args } else { nil } }
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        let trimmed = Array(args.dropFirst(2))
        state.withLock { $0.append(.call(trimmed, stdin: stdin.map { String(decoding: $0, as: UTF8.self) })) }
        return await respond(trimmed)
    }

    func sleep(_ duration: Duration) {
        state.withLock { $0.append(.sleep(duration)) }
    }

    func controller(
        bufferNames: [String] = ["mc-buf-1", "mc-buf-2"], enterDelay: Duration = .milliseconds(500)
    ) -> TmuxController {
        let names = Mutex(bufferNames)
        return TmuxController(
            runner: self, tmux: tmuxURL, server: "mc-fake", enterDelay: enterDelay,
            sleep: { [self] in self.sleep($0) },
            bufferName: { names.withLock { $0.removeFirst() } }
        )
    }
}

@Suite struct TmuxInputTests {
    @Test func oneLineIsTypedLiterallyThenEnterAfterTheDelay() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendText(name: "s1", text: "fix the -l bug; $(id)")
        #expect(recorder.entries == [
            .call(["send-keys", "-t", "=s1:", "-l", "--", "fix the -l bug; $(id)"], stdin: nil),
            .sleep(.milliseconds(500)),
            .call(["send-keys", "-t", "=s1:", "Enter"], stdin: nil),
        ])
    }

    @Test func severalLinesGoAsOneBracketedPasteFromStdin() async throws {
        let recorder = InputRecorder()
        try await recorder.controller(enterDelay: .milliseconds(700)).sendText(name: "s1", text: "first\nsecond $(x)\n")
        #expect(recorder.entries == [
            .call(["load-buffer", "-b", "mc-buf-1", "-"], stdin: "first\nsecond $(x)\n"),
            .call(["paste-buffer", "-p", "-d", "-b", "mc-buf-1", "-t", "=s1:"], stdin: nil),
            .sleep(.milliseconds(700)),
            .call(["send-keys", "-t", "=s1:", "Enter"], stdin: nil),
        ])
    }

    @Test func aCarriageReturnAlsoMeansPaste() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendText(name: "s1", text: "a\rb")
        #expect(recorder.calls.first == ["load-buffer", "-b", "mc-buf-1", "-"])
    }

    @Test func eachPasteUsesItsOwnBuffer() async throws {
        let recorder = InputRecorder()
        let controller = recorder.controller()
        try await controller.sendText(name: "s1", text: "a\nb")
        try await controller.sendText(name: "s1", text: "c\nd")
        let loads = recorder.calls.filter { $0.first == "load-buffer" }.map { $0[2] }
        #expect(loads == ["mc-buf-1", "mc-buf-2"])
    }

    @Test func theDefaultBufferNamesAreUnique() async throws {
        let recorder = InputRecorder()
        let controller = TmuxController(runner: recorder, tmux: tmuxURL, server: "mc-fake", enterDelay: .zero)
        for _ in 0..<3 { try await controller.sendText(name: "s1", text: "x\ny") }
        let names = recorder.calls.filter { $0.first == "load-buffer" }.map { $0[2] }
        #expect(Set(names).count == 3)
        #expect(names.allSatisfy { $0.hasPrefix("mc-") && $0.count == 39 })
    }

    @Test func aFailedPasteDeletesItsBufferAndSendsNoEnter() async {
        let recorder = InputRecorder { args in
            args.first == "paste-buffer" ? FakeProcessRunner.failure(1, "no pane") : FakeProcessRunner.ok()
        }
        await #expect(throws: TmuxError.commandFailed(status: 1, stderr: "no pane")) {
            try await recorder.controller().sendText(name: "s1", text: "a\nb")
        }
        #expect(recorder.calls.map(\.first) == ["load-buffer", "paste-buffer", "delete-buffer"])
        #expect(recorder.calls.last == ["delete-buffer", "-b", "mc-buf-1"])
    }

    @Test func aFailedLoadStopsThere() async {
        let recorder = InputRecorder { _ in FakeProcessRunner.failure(1, "server exited") }
        await #expect(throws: TmuxError.self) {
            try await recorder.controller().sendText(name: "s1", text: "a\nb")
        }
        #expect(recorder.calls.map(\.first) == ["load-buffer"])
    }

    @Test func emptyTextPressesEnterWithoutWaiting() async throws {
        let recorder = InputRecorder()
        try await recorder.controller().sendText(name: "s1", text: "")
        #expect(recorder.entries == [.call(["send-keys", "-t", "=s1:", "Enter"], stdin: nil)])
    }

    @Test func theDefaultSleeperReallyWaits() async throws {
        let recorder = InputRecorder()
        let controller = TmuxController(runner: recorder, tmux: tmuxURL, server: "mc-fake", enterDelay: .milliseconds(30))
        let clock = ContinuousClock()
        let started = clock.now
        try await controller.sendText(name: "s1", text: "hi")
        #expect(clock.now - started >= .milliseconds(30))
    }

    /// Text sent while another send is still waiting for its Enter lands after that Enter.
    @Test func aSendAndAnInterruptNeverInterleave() async throws {
        let gate = Gate()
        let recorder = InputRecorder()
        let controller = TmuxController(
            runner: recorder, tmux: tmuxURL, server: "mc-fake", sleep: { _ in await gate.wait() })
        let send = Task { try await controller.sendText(name: "s1", text: "long task") }
        #expect(await eventually { recorder.calls.count == 1 })
        let interrupt = Task { try await controller.interrupt(name: "s1") }
        // The interrupt is queued behind the send, which is parked before its Enter.
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.calls.count == 1)
        await gate.open()
        try await send.value
        try await interrupt.value
        #expect(recorder.calls.map(\.last) == ["long task", "Enter", "Escape"])
    }

    @Test func concurrentSendsKeepTheirOrderAndStayWhole() async throws {
        let recorder = InputRecorder()
        let queue = KeystrokeQueue()
        let controller = TmuxController(
            runner: recorder, tmux: tmuxURL, server: "mc-fake",
            sleep: { _ in try await Task.sleep(for: .milliseconds(2)) }, keystrokes: queue)
        var tasks: [Task<Void, any Error>] = []
        for index in 0..<8 {
            tasks.append(Task { try await controller.sendText(name: "s1", text: "message \(index)") })
            // Each send is queued before the next one is submitted.
            #expect(await eventually { await queue.submitted == index + 1 })
        }
        for task in tasks { try await task.value }
        let lasts = recorder.calls.compactMap(\.last)
        #expect(lasts.count == 16)
        for pair in stride(from: 0, to: 16, by: 2) {
            #expect(lasts[pair].hasPrefix("message "))
            #expect(lasts[pair + 1] == "Enter")
        }
        #expect(lasts.filter { $0 != "Enter" } == (0..<8).map { "message \($0)" })
    }

    @Test func differentSessionsDoNotWaitForEachOther() async throws {
        let gate = Gate()
        let recorder = InputRecorder()
        let controller = TmuxController(
            runner: recorder, tmux: tmuxURL, server: "mc-fake", sleep: { _ in await gate.wait() })
        let parked = Task { try await controller.sendText(name: "s1", text: "parked") }
        #expect(await eventually { recorder.calls.count == 1 })
        try await controller.interrupt(name: "s2")
        #expect(recorder.calls.last == ["send-keys", "-t", "=s2:", "Escape"])
        await gate.open()
        try await parked.value
    }

    @Test func aFailedJobDoesNotBlockTheQueue() async throws {
        let queue = KeystrokeQueue()
        struct Boom: Error {}
        await #expect(throws: Boom.self) {
            try await queue.run("s1") { () async throws -> Int in throw Boom() }
        }
        #expect(try await queue.run("s1") { 7 } == 7)
        #expect(await queue.busyKeys == 0)
    }

    @Test func aKeyboardRejectsABadName() async {
        await #expect(throws: TmuxError.invalidSessionName("a:b")) {
            try await InputRecorder().controller().withKeyboard(name: "a:b") { _ in }
        }
    }
}

/// Parks callers until opened.
actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }
}
