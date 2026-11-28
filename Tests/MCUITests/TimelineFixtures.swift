import Foundation
import MCProtocol

/// Canned timelines for the session view: an Unlighthouse report session, at fixed dates.
enum TimelineFixtures {
    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    static func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

    static func user(_ id: String, _ seconds: TimeInterval, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: at(seconds), kind: .userMessage(text: text))
    }

    static func assistant(_ id: String, _ seconds: TimeInterval, _ text: String) -> TimelineItem {
        TimelineItem(id: id, at: at(seconds), kind: .assistantText(text: text))
    }

    static func tool(_ id: String, _ seconds: TimeInterval, _ call: ToolCall) -> TimelineItem {
        TimelineItem(id: id, at: at(seconds), kind: .toolCall(call))
    }

    static func plan(_ id: String, _ seconds: TimeInterval, _ steps: [PlanStep]) -> TimelineItem {
        TimelineItem(id: id, at: at(seconds), kind: .plan(steps))
    }

    // MARK: Short

    static let short: [TimelineItem] = [
        user("u-1", 0, "Run Unlighthouse on the staging site and summarise the worst pages."),
        assistant("a-1", 4, """
        I'll scan **staging.anyway.dev** with Unlighthouse, then group the results by route.

        The report lands in `.unlighthouse/` when it's done.
        """),
    ]

    // MARK: Tool-heavy

    static let runningLint = ToolCall(
        toolUseId: "toolu-lint", name: "Bash", summary: "pnpm lint --fix", status: .running
    )

    /// The same call as `runningLint`, now finished.
    static let updatedToolCall = tool("t-6", 30, ToolCall(
        toolUseId: "toolu-lint", name: "Bash", summary: "pnpm lint --fix",
        detail: "✔ 0 problems", status: .succeeded, durationMs: 4_210
    ))

    static let toolHeavy: [TimelineItem] = [
        user("u-1", 0, "Fix the CLS regressions Unlighthouse found on /pricing and /blog."),
        assistant("a-1", 3, "Let me look at the report first, then the layout components."),
        tool("t-1", 5, ToolCall(
            toolUseId: "toolu-read", name: "Read", summary: ".unlighthouse/reports/pricing.json",
            status: .succeeded, durationMs: 38, filePath: ".unlighthouse/reports/pricing.json"
        )),
        tool("t-2", 7, ToolCall(
            toolUseId: "toolu-grep", name: "Grep", summary: "aspect-ratio in components/",
            detail: "components/Hero.vue:14\ncomponents/PostCard.vue:22", status: .succeeded, durationMs: 112
        )),
        tool("t-3", 11, ToolCall(
            toolUseId: "toolu-edit", name: "Edit", summary: "components/Hero.vue",
            detail: "-  <img :src=\"hero\">\n+  <img :src=\"hero\" width=\"1200\" height=\"630\">",
            status: .succeeded, durationMs: 95, filePath: "components/Hero.vue", linesAdded: 12, linesRemoved: 4
        )),
        tool("t-4", 16, ToolCall(
            toolUseId: "toolu-test", name: "Bash", summary: "pnpm test --run components",
            detail: "FAIL components/PostCard.spec.ts\n  expected 630 to be 600", status: .failed, durationMs: 8_340
        )),
        tool("t-5", 20, ToolCall(
            toolUseId: "toolu-mcp", name: "mcp__unlighthouse__rescan", summary: "/pricing /blog",
            status: .succeeded, durationMs: 61_200
        )),
        tool("t-6", 24, runningLint),
        assistant("a-2", 26, """
        CLS on **/pricing** drops from 0.31 to 0.04. One test still expects the old height:

        - `PostCard.spec.ts` asserts 600 px
        - the hero now reserves 630 px
        """),
    ]

    // MARK: Plan

    static let planSteps = [
        "Scan staging with Unlighthouse",
        "Group findings by route",
        "Fix layout shifts on /pricing",
        "Re-scan and write the report",
    ]

    static let withPlan: [TimelineItem] = [
        user("u-1", 0, "Produce the Unlighthouse report for this week."),
        plan("p-1", 2, planSteps.enumerated().map { index, title in
            PlanStep(title: title, state: index == 0 ? .active : .pending)
        }),
        assistant("a-1", 5, "Starting the scan."),
        plan("p-2", 40, planSteps.enumerated().map { index, title in
            PlanStep(title: title, state: index < 2 ? .done : (index == 2 ? .active : .pending))
        }),
        assistant("a-2", 42, "Grouped 37 findings into 6 routes; fixing /pricing next."),
    ]

    // MARK: Hostile

    static let hugeLine = String(repeating: "A", count: 50 * 1_024)

    static let hostile: [TimelineItem] = [
        user("u-1", 0, "\u{1B}[2J\u{1B}]0;pwned\u{07}clear the screen\u{1B}[31m red"),
        assistant("a-1", 1, """
        Safe text \u{202E}txt.exe\u{202C} with zero\u{200B}width\u{2060}joiners\u{FEFF}.

        [docs.apple.com](javascript:alert(1)) and ![tracker](https://evil.example/p.gif)
        """),
        tool("t-1", 2, ToolCall(
            toolUseId: "toolu-hostile", name: "Bash\u{1B}[8m", summary: "rm -rf /\u{202E}\u{200B}\nsecond line",
            detail: "\u{1B}[1mbold\u{1B}[0m\n\u{2066}isolate\u{2069}", status: .failed,
            filePath: "/tmp/\u{202E}gnp.sh"
        )),
        assistant("a-2", 3, hugeLine),
    ]

    // MARK: Long

    /// `count` items cycling user, assistant, tool, tool; the same for the same count.
    static func long(count: Int) -> [TimelineItem] {
        (0..<count).map { index in
            let seconds = TimeInterval(index * 3)
            switch index % 4 {
            case 0: return user("u-\(index)", seconds, "Re-run Unlighthouse on route \(index).")
            case 1: return assistant("a-\(index)", seconds, "Route \(index) scores **\(60 + index % 40)** on performance.")
            default:
                return tool("t-\(index)", seconds, ToolCall(
                    toolUseId: "toolu-\(index)", name: index % 4 == 2 ? "Bash" : "Read",
                    summary: "npx unlighthouse --site staging --route /r\(index)",
                    status: .succeeded, durationMs: 100 + index
                ))
            }
        }
    }
}
