import Foundation
import MCProtocol

/// The supervisor's housekeeping tools: what fills the Studio's disk, what AI work left
/// behind, and a clean-up it may propose. Reading returns names and sizes only, from the
/// folders `DiskScope` allows; the proposal carries only items the host's own scan calls
/// safe, and the host checks each again when the user confirms. Each tool starts a scan, so
/// each call takes one of the run's scans (`RunAllowance.scansPerRun`).
enum HousekeepingTools {
    static let diskOverview = "disk_overview"
    static let diskUsage = "disk_usage"
    static let leftovers = "ai_leftovers"
    static let proposeCleanup = "propose_cleanup"
    static let maxListed = 60
    static let maxProposed = 40
    static let unavailable = ToolRefusal("housekeeping is not available on this host")

    /// Where the supervisor runs and how it keeps house.
    static let group = SupervisorToolGroup(
        name: "housekeeping", tools: all,
        guidance: "You run on the user’s Mac Studio (macOS), the machine that hosts these sessions: questions about "
            + "“this machine”, its disk or its files are about that Mac. Look with your tools instead of giving general "
            + "advice, and say what you found. For disk space use \(diskOverview), \(diskUsage) and \(leftovers); when "
            + "the user asks to free space, call \(proposeCleanup) with ids of items the host marks safe. You never remove "
            + "anything yourself: never say something was cleaned unless the user confirmed a clean-up card and its result "
            + "said so.")

    static let all: [SupervisorTool] = [
        read(diskOverview, "The Studio's disk: its size, what is free, and what AI leftovers could give back.") { _, context in
            guard let report = await context.app.leftovers() else { return .failure(unavailable) }
            return .success(overview(report))
        },
        read(
            diskUsage,
            "Sizes in a Studio folder, largest first (names and sizes only). Allowed: the home folder's "
                + "folders, ~/Library/Caches, ~/Library/Developer, ~/.cache, ~/.npm, ~/.claude, ~/.codex, the projects, "
                + "Claude's scratch folder and the app's own folder.",
            ["path": SupervisorTool.string("An absolute path, or one starting with ~"),
             "depth": SupervisorTool.integer("1, or 2 to open the largest folders one level")],
            required: ["path"]
        ) { input, context in
            let depth = min(max(ProjectReadTools.int(input["depth"]) ?? 1, 1), 2)
            guard let path = input["path"]?.stringValue, let listing = await context.app.diskUsage(path, depth) else {
                return .failure(ToolRefusal("refused: not a folder housekeeping may look at"))
            }
            return .success(listing)
        },
        read(
            leftovers,
            "AI leftovers on the Studio: worktrees, build folders and Claude scratchpads of the user's projects, with "
                + "size and whether the host's rules allow removing each (and why), plus transcript totals."
        ) { _, context in
            guard let report = await context.app.leftovers() else { return .failure(unavailable) }
            return .success(describe(report))
        },
        SupervisorTool(
            name: proposeCleanup,
            description: "Propose removing leftovers marked safe (ids from \(leftovers)), when the user asks to clean up "
                + "or free space. The user confirms the exact items and sizes; the host checks each again.",
            inputSchema: SupervisorTool.schema(
                ["ids": .object(["type": .string("array"), "items": SupervisorTool.string, "minItems": .number(1)])],
                required: ["ids"]),
            kinds: [.chat], needsProject: false, worksInPanel: true, cost: .scan, handler: .propose(propose(_:_:))),
    ]

    private static func read(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:], required: [String] = [],
        _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties, required: required),
            kinds: [.chat], needsProject: false, cost: .scan, handler: .read(run))
    }

    /// The safe items among the named ones, as a clean-up for the user to confirm.
    @Sendable static func propose(_ input: JSONValue, _ context: ToolContext) async -> Result<ThreadAction, ToolRefusal> {
        guard case .array(let values)? = input["ids"], let report = await context.app.leftovers() else {
            return .failure(ToolRefusal("refused: give the ids of the leftovers to remove"))
        }
        let wanted = Set(values.compactMap(\.stringValue))
        let items = report.items.filter { wanted.contains($0.id) && $0.isSafe }.prefix(maxProposed)
        guard !items.isEmpty else {
            return .failure(ToolRefusal("refused: none of those is a leftover the host's rules allow removing"))
        }
        return .success(.cleanUp(items: Array(items)))
    }

    static func overview(_ report: HousekeepingReport) -> String {
        var lines: [String] = []
        if let total = report.volumeTotalBytes, let free = report.volumeFreeBytes {
            lines.append("disk: \(HousekeepingFormat.bytes(free)) free of \(HousekeepingFormat.bytes(total))")
        }
        let listed = report.items.reduce(0) { $0 + $1.bytes }
        lines.append("AI leftovers found: \(HousekeepingFormat.bytes(listed)) in \(report.items.count) items")
        lines.append("safe to remove now: \(HousekeepingFormat.bytes(report.reclaimableBytes))")
        lines += report.totals.map { "\($0.label): \(HousekeepingFormat.bytes($0.bytes)) (reported only)" }
        if !report.isComplete { lines.append("the scan ran out of time: sizes are lower bounds") }
        return lines.joined(separator: "\n")
    }

    static func describe(_ report: HousekeepingReport) -> String {
        let items = report.items.prefix(maxListed).map { item in
            [SupervisorText.line(item.id, maxBytes: 400), HousekeepingFormat.bytes(item.bytes), item.isSafe ? "safe" : "not safe",
             SupervisorText.line(item.note, maxBytes: 200)].joined(separator: " · ")
        }
        return ([overview(report), "items (id · size · safe? · why):"] + (items.isEmpty ? ["(none)"] : items)).joined(separator: "\n")
    }
}
