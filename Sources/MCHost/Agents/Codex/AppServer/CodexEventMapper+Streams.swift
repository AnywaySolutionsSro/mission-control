import Foundation
import MCProtocol

/// What grows while a turn runs: a reply's text, a plan, a command's output, the turn's
/// todo list and its diff. The work per delta is bounded and does not grow with the
/// conversation.
extension CodexEventMapper {
    static let maxDeltaBytes = 64 << 10
    static let maxPlanBytes = 16 << 10
    static let maxPlanStreams = 8
    static let maxPlanSteps = 64
    /// The raw end of a running command's output that is kept.
    static let maxOutputBytes = 2 * CodexShown.detailBytes
    /// A running command's row is replaced at most this often while its output streams.
    static let outputInterval: TimeInterval = 0.05
    static let maxDiffFiles = 512
    /// The session's todo list (`turn/plan/updated`): one row, replaced by each update.
    static let todoItemId = "plan"
    private static let diffHeader = "diff --git "

    // MARK: Deltas

    /// A piece of the agent's reply. It is cut to `maxDeltaBytes` and otherwise passed on as
    /// sent: `LiveTimeline` cleans the text once joined.
    mutating func messageGrew(_ params: JSONValue) -> [AgentEvent] {
        guard let delta = Self.delta(params), isStreaming(delta.id, as: .assistant) else { return [] }
        return [.textDelta(itemId: delta.id, text: CodexShown.head(delta.text, maxBytes: Self.maxDeltaBytes))]
    }

    /// A piece of a plan. A plan is never the assistant's words: its stream is kept here and
    /// shown as plan steps, each time a line completes. Each line is read once. A plan that
    /// reaches `maxPlanBytes` stops growing there: nothing later is added, so no piece is
    /// ever missing from the middle. The completed item then carries the plan.
    mutating func planGrew(_ params: JSONValue, at now: Date) -> [AgentEvent] {
        guard let delta = Self.delta(params), isStreaming(delta.id, as: .plan) else { return [] }
        if plans.value(delta.id) == nil { plans.set(delta.id, PlanStream()) }
        var steps: [PlanStep]?
        // In place: the plan's text is not copied for each delta.
        plans.update(delta.id) { steps = $0.grow(by: delta.text) }
        return steps.map { show(delta.id, .plan, $0.isEmpty ? nil : .plan($0), final: false, at: now) } ?? []
    }

    /// A piece of a running command's output: the row's detail is the end of what streamed.
    mutating func outputGrew(_ params: JSONValue, at now: Date) -> [AgentEvent] {
        guard let delta = Self.delta(params), var entry = running.value(delta.id), entry.call.name == Self.shellTool else { return [] }
        entry.output = CodexShown.end(entry.output + CodexShown.end(delta.text, maxBytes: Self.maxOutputBytes), maxBytes: Self.maxOutputBytes)
        let isDue = entry.shownAt.map { !(0..<Self.outputInterval).contains(now.timeIntervalSince($0)) } ?? true
        if isDue {
            entry.shownAt = now
            entry.call = Self.rebuilt(entry.call, detail: Self.outputDetail(entry.output))
        }
        running.set(delta.id, entry)
        return isDue ? show(delta.id, .tool, .toolCall(entry.call), final: false, at: entry.at) : []
    }

    private static func delta(_ params: JSONValue) -> (id: String, text: String)? {
        guard let id = WireField.id(params, "itemId"), let text = WireField.string(params, "delta"), !text.isEmpty else { return nil }
        return (id, text)
    }

    /// True while `id` may still grow as a row of kind `tag`: it remembers the id as `tag`'s.
    /// False once the item completed, so a late delta never reopens a finished row.
    private mutating func isStreaming(_ id: String, as tag: ItemTag) -> Bool {
        guard accepts(id, as: tag), seen.value(id)?.closed != true else { return false }
        _ = show(id, tag, nil, final: false, at: .distantPast)
        return true
    }

    // MARK: Plans

    /// `turn/plan/updated`: the agent's todo list.
    mutating func planUpdated(_ params: JSONValue, at now: Date) -> [AgentEvent] {
        guard let raw = WireField.array(params, "plan") else { return [] }
        let steps = raw.prefix(Self.maxPlanSteps).compactMap { step -> PlanStep? in
            let title = CodexShown.line(WireField.string(step, "step") ?? "")
            let state: PlanStep.State = switch WireField.string(step, "status") {
            case "inProgress": .active
            case "completed": .done
            default: .pending
            }
            return title.isEmpty ? nil : PlanStep(title: title, state: state)
        }
        return show(Self.todoItemId, .plan, .plan(steps), final: false, at: now)
    }

    /// A plan's text as steps, one per line that says something; `nil` when none does.
    static func planKind(_ text: String) -> TimelineItem.Kind? {
        var stream = PlanStream()
        guard let steps = stream.grow(by: CodexShown.head(text, maxBytes: maxPlanBytes - 1) + "\n"), !steps.isEmpty else { return nil }
        return .plan(steps)
    }

    /// One line of a plan without its Markdown marker: a heading's `#`, a bullet, a number,
    /// a checkbox. A ticked checkbox is a step that is done.
    static func planStep(_ line: Substring) -> PlanStep? {
        var rest = Substring(TextSanitizer.plain(String(line.prefix(4 * CodexShown.summaryLength)), maxLength: 2 * CodexShown.summaryLength))
        let marker = marker(of: rest)
        if marker > 0, rest.dropFirst(marker).first == " " {
            rest = rest.dropFirst(marker + 1)
        }
        var state = PlanStep.State.pending
        for box in ["[ ] ", "[x] ", "[X] "] where rest.hasPrefix(box) {
            state = box == "[ ] " ? .pending : .done
            rest = rest.dropFirst(box.count)
        }
        let title = TextSanitizer.plain(String(rest), maxLength: CodexShown.summaryLength)
        return title.isEmpty ? nil : PlanStep(title: title, state: state)
    }

    /// How many Characters of `line` are a list or heading marker: `#`s, one of `-*+`, or a
    /// number with `.` or `)`. Zero when it starts with none.
    private static func marker(of line: Substring) -> Int {
        let digits = line.prefix { ("0"..."9").contains($0) }.count
        if digits > 0 {
            let next = line.dropFirst(digits).first
            return next == "." || next == ")" ? digits + 1 : 0
        }
        if let first = line.first, "-*+".contains(first) { return 1 }
        return line.prefix { $0 == "#" }.count
    }

    // MARK: The turn's diff

    /// `turn/diff/updated`: the lines the turn added to and removed from each file. A patch
    /// that is the only one of the turn to touch its one file takes its counts from here.
    mutating func diffUpdated(_ params: JSONValue) -> [AgentEvent] {
        guard let diff = WireField.string(params, "diff") else { return [] }
        let files = Self.fileStats(diff)
        var touched: [String: Int] = [:]
        for patch in patches.entries {
            for path in patch.value.paths { touched[path, default: 0] += 1 }
        }
        var events: [AgentEvent] = []
        for (id, patch) in patches.entries {
            guard patch.paths.count == 1, touched[patch.paths[0]] == 1, let stats = Self.stats(for: patch.paths[0], in: files),
                  stats.added != patch.call.linesAdded || stats.removed != patch.call.linesRemoved
            else { continue }
            let call = Self.rebuilt(patch.call, detail: patch.call.detail, added: stats.added, removed: stats.removed)
            patches.set(id, Patch(at: patch.at, call: call, paths: patch.paths, input: patch.input))
            if var entry = running.value(id) {
                entry.call = call
                running.set(id, entry)
            }
            events += show(id, .tool, .toolCall(call), final: false, at: patch.at)
        }
        return events
    }

    /// The counts of each file of a `git diff`, by the path after `b/`.
    static func fileStats(_ diff: String) -> [String: CodexDiffStats] {
        var files: [String: CodexDiffStats] = [:]
        for section in ("\n" + diff).components(separatedBy: "\n" + diffHeader).dropFirst().prefix(maxDiffFiles) {
            let header = section.prefix { !$0.isNewline }
            guard let split = header.range(of: " b/", options: .backwards) else { continue }
            files[String(header[split.upperBound...])] = CodexDiffStats(diff: String(section.dropFirst(header.count)))
        }
        return files
    }

    /// The counts for a patch's absolute `path`: the diff names files from the repository's
    /// root, so the longest end of the path that the diff names is the file.
    static func stats(for path: String, in files: [String: CodexDiffStats]) -> CodexDiffStats? {
        var rest = Substring(CodexShown.head(path, maxBytes: CodexShown.pathLength))
        while files[String(rest)] == nil, let slash = rest.firstIndex(of: "/") {
            rest = rest[rest.index(after: slash)...]
        }
        return files[String(rest)]
    }
}

/// A plan as it streams: the steps of its completed lines, and the line still being written.
struct PlanStream: Sendable {
    private var steps: [PlanStep] = []
    private var line = ""
    private var bytes = 0
    private var isFull = false

    /// Adds a piece. Returns the steps to show when a line completed (the unfinished line
    /// is the last step), else `nil`. Nothing is added once the plan is full.
    mutating func grow(by text: String) -> [PlanStep]? {
        guard !isFull else { return nil }
        bytes += text.utf8.count
        guard bytes <= CodexEventMapper.maxPlanBytes else {
            isFull = true
            return nil
        }
        line += text
        guard text.contains(where: \.isNewline) else { return nil }
        let lines = line.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for complete in lines.dropLast() where steps.count < CodexEventMapper.maxPlanSteps {
            if let step = CodexEventMapper.planStep(complete) { steps.append(step) }
        }
        line = lines.suffix(1).joined()
        let unfinished = steps.count < CodexEventMapper.maxPlanSteps ? CodexEventMapper.planStep(Substring(line)) : nil
        return steps + (unfinished.map { [$0] } ?? [])
    }
}
