import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// A parser for test transcripts: each line is `<id> <text>`. The text `PLAN` makes a plan,
/// `UNKNOWN` an unknown item, `BIG` a 300 KB message, `NONE` no item at all. Every item
/// carries the line number this parser instance has reached (`text#n`), so a fresh parser
/// after a reset is visible.
struct FakeParser: TimelineParser {
    private var lines = 0

    mutating func consume(line: Substring) -> [TimelineItem] {
        lines += 1
        let parts = line.split(separator: " ", maxSplits: 1)
        let id = String(parts[0])
        let text = parts.count > 1 ? String(parts[1]) : ""
        let kind: TimelineItem.Kind
        switch text {
        case "NONE": return []
        case "PLAN": kind = .plan([PlanStep(title: "step", state: .active)])
        case "UNKNOWN": kind = .unknown
        case "BIG": kind = .assistantText(text: String(repeating: "x", count: 300_000))
        default: kind = .userMessage(text: "\(text)#\(lines)")
        }
        return [TimelineItem(id: id, at: Date(timeIntervalSince1970: 0), kind: kind)]
    }
}

/// Records what the service delivers to one client; `accepting` false makes delivery fail.
final class TimelineRecorder: Sendable {
    private let state = Mutex<(messages: [ServerMessage], accepting: Bool)>(([], true))
    let id = UUID()

    var client: TimelineClient {
        TimelineClient(id: id) { [self] message in
            state.withLock { state in
                guard state.accepting else { return false }
                state.messages.append(message)
                return true
            }
        }
    }

    func refuse() { state.withLock { $0.accepting = false } }

    var messages: [ServerMessage] { state.withLock { $0.messages } }

    /// Every timeline message as (item ids, reset).
    var batches: [(ids: [String], reset: Bool)] {
        messages.compactMap { message in
            guard case .timeline(_, let items, let reset) = message else { return nil }
            return (items.map(\.id), reset)
        }
    }

    /// Item texts of all timeline messages, in order.
    var texts: [String] {
        messages.flatMap { message -> [String] in
            guard case .timeline(_, let items, _) = message else { return [] }
            return items.map { item in
                switch item.kind {
                case .userMessage(let text): text
                case .plan: "PLAN"
                default: "?"
                }
            }
        }
    }
}

/// A temporary `projects` root with one project directory and a transcript path in it.
struct TranscriptDir {
    let base: URL
    let root: URL
    let project: URL
    let sessionId = UUID().uuidString.lowercased()

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-tl-" + UUID().uuidString.prefix(8))
        root = base.appendingPathComponent("projects")
        project = root.appendingPathComponent("-tmp-demo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    var transcript: URL { project.appendingPathComponent(sessionId + ".jsonl") }

    func append(_ text: String, to url: URL? = nil) throws {
        let url = url ?? transcript
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }
}

/// A service whose own loop never ticks (tests call `tick`). Unless `realClock`, its clock
/// stands still, so an `ingest` pushes nothing by itself: what it stores goes out on the
/// next tick.
func manualService(
    settings: TimelineService.Settings = TimelineService.Settings(),
    realClock: Bool = false,
    log: @escaping @Sendable (String) -> Void = { _ in }
) -> TimelineService {
    let start = ContinuousClock.now
    return TimelineService(
        settings: settings, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) },
        now: { realClock ? .now : start }, log: log)
}

/// Feeds a service test lines, as the engine feeds it a driver's events: each line is
/// `<id> <text>`, read by one `FakeParser` for the feed's life (so `text#n` counts lines
/// across appends).
final class TimelineFeed: Sendable {
    let service: TimelineService
    let sessionId: String
    private let parser = Mutex(FakeParser())

    init(_ service: TimelineService, sessionId: String = "s-1") {
        self.service = service
        self.sessionId = sessionId
    }

    /// The items of `text`'s lines.
    func items(_ text: String) -> [TimelineItem] {
        parser.withLock { parser in text.split(separator: "\n").flatMap { parser.consume(line: $0) } }
    }

    /// Stores the items of `text`'s lines; with `reset`, in place of everything stored.
    func append(_ text: String, reset: Bool = false) async {
        await service.ingest(sessionId: sessionId, items: items(text), reset: reset)
    }
}

func timelineSession(_ id: String = "s-1", agent: AgentKind = .claude) -> SessionInfo {
    SessionInfo(id: id, name: "mc-demo", projectPath: "/tmp/demo", status: .working, lastActivity: Date(), task: nil, agent: agent)
}

/// Collects log lines.
final class LogRecorder: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func record(_ line: String) { lines.withLock { $0.append(line) } }
}

/// The host log's event-flow lines (W4-LIVE): subscribers, status changes.
func isFlowLog(_ line: String) -> Bool {
    line.hasPrefix("host: a local client ") || line.hasPrefix("host: a remote client ")
        || line.contains(" → ")
}
