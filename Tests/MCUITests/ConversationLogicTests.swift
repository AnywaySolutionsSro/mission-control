import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

extension TimelineFixtures {
    /// Rows the way the store derives them: consecutive tool calls share one strip, keyed
    /// by the first call's item id; plans are not rows.
    static func rows(_ items: [TimelineItem]) -> [TimelineRow] {
        var rows: [TimelineRow] = []
        for item in items {
            switch item.kind {
            case .userMessage(let text):
                rows.append(.user(id: item.id, at: item.at, text: text))
            case .assistantText(let text):
                rows.append(.assistant(id: item.id, at: item.at, text: text))
            case .toolCall(let call):
                if case .tools(let id, let calls)? = rows.last {
                    rows[rows.count - 1] = .tools(id: id, calls: calls + [ToolCallRow(call)])
                } else {
                    rows.append(.tools(id: item.id, calls: [ToolCallRow(call)]))
                }
            default:
                continue
            }
        }
        return rows
    }

    /// Every tool call of `toolHeavy`, in order.
    static var toolHeavyCalls: [ToolCallRow] {
        toolHeavy.compactMap { item in
            guard case .toolCall(let call) = item.kind else { return nil }
            return ToolCallRow(call)
        }
    }

    static func call(_ toolUseId: String) -> ToolCallRow {
        toolHeavyCalls.first { $0.id == toolUseId }!
    }
}

struct TailFollowLogicTests {
    @Test func pillWords() {
        #expect(TailFollowLogic.pillTitle(unseen: 0) == "↓ Jump to latest")
        #expect(TailFollowLogic.pillTitle(unseen: 4) == "↓ Jump to latest · 4 new")
        #expect(TailFollowLogic.pillKeys == "End ⌘↓")
        #expect(TailFollowLogic.pillAccessibilityLabel(unseen: 0) == "Jump to the latest message")
        #expect(TailFollowLogic.pillAccessibilityLabel(unseen: 1) == "1 new item, jump to the latest")
        #expect(TailFollowLogic.pillAccessibilityLabel(unseen: 7) == "7 new items, jump to the latest")
    }

    @Test func metricsMeasureTheDistanceToTheBottom() {
        #expect(TailFollowLogic.distanceFromBottom(offsetY: 560, containerHeight: 400, contentHeight: 1_000) == 40)
        let geometry = ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 100.4), contentSize: CGSize(width: 800, height: 2_000.2),
            contentInsets: EdgeInsets(), containerSize: CGSize(width: 800, height: 600)
        )
        #expect(ListMetrics(geometry) == ListMetrics(contentHeight: 2_000, distanceFromBottom: 1_300))
    }

    @Test(arguments: [
        (ScrollPhase.idle, false), (.animating, false),
        (.tracking, true), (.interacting, true), (.decelerating, true),
    ])
    func onlyTheUsersScrollingCounts(phase: ScrollPhase, userDriven: Bool) {
        #expect(TailFollowLogic.isUserDriven(phase) == userDriven)
    }

    @Test func tailKeyChangesWhenARowArrivesOrTheLastStripGrows() {
        #expect(TailFollowLogic.tailKey([]) == TailFollowLogic.TailKey(count: 0, lastId: nil, lastCalls: 0))
        let rows = TimelineFixtures.rows(TimelineFixtures.toolHeavy)
        let key = TailFollowLogic.tailKey(rows)
        #expect(key == TailFollowLogic.TailKey(count: rows.count, lastId: "a-2", lastCalls: 0))
        let strip = TimelineRow.tools(id: "t-1", calls: Array(TimelineFixtures.toolHeavyCalls.prefix(2)))
        let grown = TimelineRow.tools(id: "t-1", calls: TimelineFixtures.toolHeavyCalls)
        #expect(TailFollowLogic.tailKey([strip]).lastCalls == 2)
        #expect(TailFollowLogic.tailKey([strip]) != TailFollowLogic.tailKey([grown]))
        #expect(TailFollowLogic.callCount(.user(id: "u", at: TimelineFixtures.base, text: "x")) == 0)
    }

    @Test func fixtureRowsGroupConsecutiveTools() {
        let rows = TimelineFixtures.rows(TimelineFixtures.toolHeavy + TimelineFixtures.withPlan)
        #expect(rows.map(\.id) == ["u-1", "a-1", "t-1", "a-2", "u-1", "a-1", "a-2"])
        guard case .tools(_, let calls) = rows[2] else {
            Issue.record("not a strip")
            return
        }
        #expect(calls.count == 6)
    }
}

@MainActor
struct ConversationListActionTests {
    final class Reports {
        var scrolls: [ScrollReport] = []
        var jumps = 0
    }

    struct ScrollReport: Equatable {
        let distance: CGFloat
        let byUser: Bool
    }

    static var reading: TailFollower { TailFollower().scrolled(distanceFromBottom: 600, byUser: true) }

    func list(following: Bool, reports: Reports, earlier: @escaping () -> Void = {}) -> ConversationList {
        ConversationList(
            rows: TimelineFixtures.rows(TimelineFixtures.short),
            hasEarlier: true,
            follow: TailFollowInput(
                follower: following ? TailFollower() : Self.reading,
                onScroll: { reports.scrolls.append(ScrollReport(distance: $0, byUser: $1)) },
                onJumpToLatest: { reports.jumps += 1 }
            ),
            onShowEarlier: earlier
        )
    }

    /// The list's geometry path: crossing the follow line is reported (outside a window
    /// the phase is idle, so not by the user); moving on either side of it is not.
    @Test func geometryReportsCrossingTheFollowLine() {
        let reports = Reports()
        let view = list(following: true, reports: reports)
        let bottom = ListMetrics(contentHeight: 1_000, distanceFromBottom: 0)
        view.geometryChanged(bottom, ListMetrics(contentHeight: 1_000, distanceFromBottom: 30))
        view.geometryChanged(bottom, ListMetrics(contentHeight: 1_000, distanceFromBottom: 300))
        #expect(reports.scrolls == [ScrollReport(distance: 300, byUser: false)])
        view.phaseChanged(.idle, .interacting)
    }

    /// Rows that grew below the viewport while following take the list down to them; the
    /// move is reported once, as crossing the follow line, and never as the user's.
    @Test func growthBelowWhileFollowingScrollsToTheBottom() {
        let reports = Reports()
        let view = list(following: true, reports: reports)
        let (old, grown) = (
            ListMetrics(contentHeight: 1_000, distanceFromBottom: 0), ListMetrics(contentHeight: 1_400, distanceFromBottom: 400)
        )
        #expect(TailFollowLogic.react(old: old, new: grown, follower: TailFollower(), userScrolling: false).scroll == .followToBottom)
        view.geometryChanged(old, grown)
        #expect(reports.scrolls == [ScrollReport(distance: 400, byUser: false)])
        #expect(reports.jumps == 0)
    }

    /// A fresh list starts at its bottom: a reading follower is told so, a following one
    /// is left alone.
    @Test func aFreshListAtItsBottomFollows() {
        let reports = Reports()
        list(following: false, reports: reports).appeared()
        #expect(reports.jumps == 1)
        list(following: true, reports: reports).appeared()
        #expect(reports.jumps == 1)
        // On the turn cursor's row the list goes back to it, still reading.
        var onCursor = list(following: false, reports: reports)
        onCursor.cursorId = "a-1"
        onCursor.appeared()
        #expect(reports.jumps == 1)
    }

    @Test func followsAndJumps() {
        let reports = Reports()
        list(following: true, reports: reports).followTail()
        list(following: false, reports: reports).followTail()
        list(following: false, reports: reports).jumpToLatest()
        #expect(reports.jumps == 1)
        let input = TailFollowInput.following
        input.onScroll(0, true)
        input.onJumpToLatest()
        #expect(input.isFollowing && input.unseenCount == 0 && !input.showsKeys)
        // Re-armed by a key: the list scrolls, from wherever it was.
        list(following: true, reports: reports).followingChanged(false, true)
        list(following: true, reports: reports).rowsChanged(TailFollowLogic.Ends([]), TailFollowLogic.Ends([]))
    }

    @Test func rowBuilderPassesTheAgentName() {
        let reports = Reports()
        var view = list(following: true, reports: reports)
        view.agentName = "Codex"
        let row = view.row(TimelineFixtures.rows(TimelineFixtures.short)[1])
        #expect(row.agentName == "Codex")
    }

    @Test func capsuleOpensItsDetailAndCopies() throws {
        let call = TimelineFixtures.call("toolu-edit")
        let capsule = ToolCapsule(call: call)
        capsule.toggleDetail()
        #expect(capsule.detail().call == call)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("mc-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        ToolDetailView(call: call, pasteboard: pasteboard).copy()
        #expect(pasteboard.string(forType: .string) == "-  <img :src=\"hero\">\n+  <img :src=\"hero\" width=\"1200\" height=\"630\">")
    }
}

struct ToolTextTests {
    @Test func titles() {
        #expect(ToolText.title(TimelineFixtures.call("toolu-read")) == "Read pricing.json")
        #expect(ToolText.title(TimelineFixtures.call("toolu-edit")) == "Hero.vue")
        #expect(ToolText.title(TimelineFixtures.call("toolu-test")) == "pnpm test --run components")
        #expect(ToolText.title(TimelineFixtures.call("toolu-grep")) == "Grep aspect-ratio in components/")
        #expect(ToolText.title(TimelineFixtures.call("toolu-mcp")) == "rescan /pricing /blog")
        let bare = ToolCallRow(ToolCall(toolUseId: "b", name: "Bash", summary: "", status: .running))
        #expect(ToolText.title(bare) == "Bash")
        let emptyPath = ToolCallRow(ToolCall(toolUseId: "p", name: "Read", summary: "x", status: .running, filePath: ""))
        #expect(ToolText.title(emptyPath) == "Read x")
    }

    @Test func namesAndFiles() {
        #expect(ToolText.displayName("mcp__server__tool") == "tool")
        #expect(ToolText.displayName("mcp__") == "mcp__")
        #expect(ToolText.displayName("Read") == "Read")
        #expect(ToolText.fileName("a/b/c.swift") == "c.swift")
        #expect(ToolText.fileName("/") == "/")
        #expect(ToolText.fileName("") == "")
    }

    @Test func countsAndDurations() {
        let edit = TimelineFixtures.call("toolu-edit")
        #expect(ToolText.isEdit(edit))
        #expect(ToolText.added(edit) == "+12")
        #expect(ToolText.removed(edit) == "−4")
        let read = TimelineFixtures.call("toolu-read")
        #expect(!ToolText.isEdit(read))
        #expect(ToolText.added(read) == nil && ToolText.removed(read) == nil)
        #expect(ToolText.duration(ms: 38) == "38 ms")
        #expect(ToolText.duration(ms: 999) == "999 ms")
        #expect(ToolText.duration(ms: 4_210) == "4.2 s")
        #expect(ToolText.duration(ms: 8_340) == "8.3 s")
        #expect(ToolText.duration(ms: 61_200) == "1 min 1 s")
    }

    @Test func helpAndAccessibility() {
        #expect(ToolText.help(TimelineFixtures.call("toolu-test")) == "Bash · pnpm test --run components · failed in 8.3 s")
        #expect(ToolText.help(ToolCallRow(TimelineFixtures.runningLint)) == "Bash · pnpm lint --fix · running")
        #expect(ToolText.stripLabel(Array(TimelineFixtures.toolHeavyCalls.prefix(1))) == "Ran 1 tool: Read pricing.json, succeeded")
        #expect(ToolText.stripLabel(TimelineFixtures.toolHeavyCalls) == """
        Ran 6 tools: Read pricing.json, succeeded; Grep aspect-ratio in components/, succeeded; \
        Edit Hero.vue, 12 added, 4 removed; Bash pnpm test --run components, failed; \
        mcp__unlighthouse__rescan /pricing /blog, succeeded; Bash pnpm lint --fix, running
        """)
        let onlyAdded = ToolCallRow(ToolCall(toolUseId: "w", name: "Write", summary: "a.txt", status: .succeeded, linesAdded: 3))
        #expect(ToolText.accessibilityPhrase(onlyAdded) == "Write a.txt, 3 added, 0 removed")
        let onlyRemoved = ToolCallRow(ToolCall(toolUseId: "w", name: "Edit", summary: "", status: .failed, linesRemoved: 3))
        #expect(ToolText.accessibilityPhrase(onlyRemoved) == "Edit, failed")
        let removedOk = ToolCallRow(ToolCall(toolUseId: "w", name: "Edit", summary: "", status: .succeeded, linesRemoved: 3))
        #expect(ToolText.accessibilityPhrase(removedOk) == "Edit, 0 added, 3 removed")
    }

    @Test func copyText() {
        #expect(ToolText.copyText(ToolCallRow(TimelineFixtures.runningLint)) == "pnpm lint --fix")
        let empty = ToolCallRow(ToolCall(toolUseId: "e", name: "Bash", summary: "ls", detail: "", status: .succeeded))
        #expect(ToolText.copyText(empty) == "ls")
        #expect(ToolText.copyText(TimelineFixtures.call("toolu-grep")) == "components/Hero.vue:14\ncomponents/PostCard.vue:22")
    }

    @Test func tones() {
        #expect(ToolTone.of(TimelineFixtures.call("toolu-lint")) == .running)
        #expect(ToolTone.of(TimelineFixtures.call("toolu-test")) == .failed)
        #expect(ToolTone.of(TimelineFixtures.call("toolu-edit")) == .edit)
        #expect(ToolTone.of(TimelineFixtures.call("toolu-read")) == .neutral)
        #expect(ToolTone.neutral.fill == Layers.panel)
        #expect(ToolTone.failed.fill == Palette.dangerSoft)
        #expect(ToolTone.edit.ink == Palette.success)
        #expect(ToolTone.running.text == Palette.textPrimary)
        #expect(ToolDetailText.outcomeColor(.running) == Palette.accent)
        #expect(ToolDetailText.outcome(TimelineFixtures.call("toolu-edit")) == "succeeded in 95 ms")
        #expect(ToolDetailText.outcome(TimelineFixtures.call("toolu-lint")) == "running")
    }
}

struct DiffLineTests {
    @Test func classifiesLinesAndDropsTheLineMarkers() {
        let detail = ["--- a/x", "+++ b/x", "-old", "+new", " same", ""].joined(separator: CardText.lineBreak)
        let lines = DiffLine.parse(detail)
        #expect(lines.map(\.kind) == [.context, .context, .removed, .added, .context, .context])
        #expect(lines.map(\.text) == ["--- a/x", "+++ b/x", "-old", "+new", " same", ""])
        #expect(lines.map(\.id) == Array(0..<6))
        #expect(DiffLine.isDiff(lines))
        #expect(!DiffLine.isDiff(DiffLine.parse("plain output")))
    }

    @Test func colours() {
        #expect(DiffView.fill(.added) == Palette.successSoft)
        #expect(DiffView.fill(.removed) == Palette.dangerSoft)
        #expect(DiffView.fill(.context) == .clear)
        #expect(DiffView.ink(.context) == Palette.textPrimary)
        #expect(DiffLineView.display("") == " ")
        #expect(DiffLineView.display("+a") == "+a")
    }
}

struct LayoutMathTests {
    @Test func flowWrapsAndClampsWideItems() {
        let sizes = [CGSize(width: 100, height: 20), CGSize(width: 100, height: 30), CGSize(width: 100, height: 20), CGSize(width: 500, height: 20)]
        let frames = FlowLayout.frames(sizes: sizes, width: 250, spacing: 10)
        #expect(frames == [
            CGRect(x: 0, y: 0, width: 100, height: 20),
            CGRect(x: 110, y: 0, width: 100, height: 30),
            CGRect(x: 0, y: 40, width: 100, height: 20),
            CGRect(x: 0, y: 70, width: 250, height: 20),
        ])
        #expect(FlowLayout.bounding(frames) == CGSize(width: 250, height: 90))
        #expect(FlowLayout.bounding([]) == .zero)
    }

    @Test func bubblesSitOnTheSpeakersSide() {
        let bounds = CGRect(x: 10, y: 0, width: 400, height: 50)
        #expect(BubbleColumn.originX(in: bounds, width: 100, alignment: .trailing) == 310)
        #expect(BubbleColumn.originX(in: bounds, width: 100, alignment: .leading) == 10)
    }

    @Test func bubbleWords() {
        #expect(BubbleText.userLabel("hi") == "You: hi")
        #expect(BubbleText.assistantLabel("ok", agentName: "Codex") == "Codex: ok")
        #expect(BubbleText.timestamp(TimelineFixtures.base) == TimelineFixtures.base.formatted(date: .abbreviated, time: .shortened))
    }
}
