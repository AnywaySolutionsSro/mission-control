import Foundation
import MCProtocol
import Synchronization

/// The log of one running update (spec §17.4): the command line, then the command's output
/// as it arrives, stdout and stderr merged in the order they were read. Each line is cleaned
/// (`TextSanitizer.plain`: escape sequences, control, bidi and hidden characters; a carriage
/// return ends a line too) and its tokens hidden (`ConfigRedactor.hideTokens`). The tail
/// handed out is the last whole lines within `UpdateRunner.maxLogBytes`.
final class LiveLog: Sendable {
    /// A clean line longer than this is cut, with "…".
    static let maxLineCharacters = 2_000
    /// A pipe's unfinished line longer than this is taken as a line of its own, but for its
    /// last `carriedBytes`, which start the next line: a token cut at the flush is still
    /// whole in one of the two.
    static let maxPartialBytes = 8 << 10
    static let carriedBytes = 256

    private struct State {
        var lines: [String] = []
        var bytes = 0
        var partial: [OutputPipe: Data] = [:]
        var lastSent: ContinuousClock.Instant?
        var finished = false
    }

    let command: String
    private let interval: Duration
    private let onLog: @Sendable (String) -> Void
    private let state = Mutex(State())

    /// `onLog` gets the tail at most every `interval` while output arrives.
    init(command: String, interval: Duration, onLog: @escaping @Sendable (String) -> Void) {
        self.command = command
        self.interval = interval
        self.onLog = onLog
    }

    /// The command line and the last lines, within `UpdateRunner.maxLogBytes`.
    var tail: String { state.withLock { Self.tail([command] + $0.lines) } }

    /// Takes a chunk of `pipe`'s output; sends the tail when `interval` has passed since the
    /// last one. The tail is sent under the lock, so tails never go out of order.
    func append(_ data: Data, from pipe: OutputPipe) {
        state.withLock { state in
            guard !state.finished else { return }
            var buffer = (state.partial[pipe] ?? Data()) + data
            while let cut = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                Self.add(buffer[buffer.startIndex..<cut], to: &state)
                buffer = Data(buffer[buffer.index(after: cut)...])
            }
            if buffer.count > Self.maxPartialBytes {
                let cut = buffer.count - Self.carriedBytes
                Self.add(buffer.prefix(cut), to: &state)
                buffer = Data(buffer.suffix(Self.carriedBytes))
            }
            state.partial[pipe] = buffer
            let now = ContinuousClock.now
            if let last = state.lastSent, now - last < interval { return }
            state.lastSent = now
            onLog(Self.tail([command] + state.lines))
        }
    }

    /// The command ended: the unfinished lines (stdout's, then stderr's) and `note`, a line
    /// the host writes, are added. Nothing is taken after this.
    func finish(note: String? = nil) {
        state.withLock { state in
            for pipe in [OutputPipe.stdout, .stderr] { Self.add(state.partial[pipe] ?? Data(), to: &state) }
            state.partial = [:]
            if let note { Self.add(Data(note.utf8), to: &state) }
            state.finished = true
        }
    }

    /// One line, cleaned; an empty one is left out. The kept lines stay within twice the
    /// tail's bytes.
    private static func add<D: DataProtocol>(_ bytes: D, to state: inout State) {
        let line = clean(String(decoding: bytes, as: UTF8.self))
        guard !line.isEmpty else { return }
        state.lines.append(line)
        state.bytes += line.utf8.count + 1
        if state.bytes > 2 * UpdateRunner.maxLogBytes {
            let kept = tail(state.lines).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            state.lines = kept
            state.bytes = kept.reduce(0) { $0 + $1.utf8.count + 1 }
        }
    }

    /// Tokens are hidden before the line is cut (so a cut never leaves half a token) and
    /// again after cleaning (which can join a token an escape sequence split).
    static func clean(_ text: String) -> String {
        ConfigRedactor.hideTokens(TextSanitizer.plain(ConfigRedactor.hideTokens(text), maxLength: maxLineCharacters))
    }

    /// The last whole lines of `lines` that fit in `UpdateRunner.maxLogBytes`, joined by newlines.
    static func tail(_ lines: [String]) -> String {
        var kept: [String] = []
        var bytes = 0
        for line in lines.reversed() {
            bytes += line.utf8.count + 1
            guard bytes <= UpdateRunner.maxLogBytes + 1 else { break }
            kept.append(line)
        }
        return kept.reversed().joined(separator: "\n")
    }
}

/// The latest log of an update, for the message that says how it ended.
final class UpdateLog: Sendable {
    private let text = Mutex("")

    var value: String { text.withLock { $0 } }
    func set(_ log: String) { text.withLock { $0 = log } }
}
