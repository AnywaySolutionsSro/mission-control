import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Spec §8a.2 as counts that no machine changes: rows built, row views that differ, blocks
/// parsed, cache entries made and measurements taken per streamed update.
@MainActor
struct StreamingWorkTests {
    typealias F = TimelineFixtures
    typealias L = LongConversation

    @Test func oneDeltaInvalidatesExactlyOneRow() {
        let model = L.model(items: 5_000, streaming: "m-last")
        let probe = RowProbe(model.timeline(for: L.sessionId))
        model.applyTimeline(sessionId: L.sessionId, items: [L.grow("m-last", by: "more text ", in: model)], reset: false)
        #expect(probe.recomputedRows == ["m-last"])
        // Windowed, whatever the total.
        #expect(probe.visibleRowCount == 200)
        #expect(probe.store.rowCount > 3_000)
    }

    /// What SwiftUI compares before it draws a row again: after a delta, one row view of
    /// the window differs from the one before it.
    @Test func oneDeltaChangesExactlyOneRowView() {
        let model = L.model(items: 5_000, streaming: "m-last")
        let store = model.timeline(for: L.sessionId)
        func views() -> [TimelineRowView] {
            store.visibleRows.map {
                TimelineRowView(row: $0, agentName: "Claude", attachments: [:], expansion: .collapsed, onToggleStrip: { _ in })
            }
        }
        let before = views()
        model.applyTimeline(sessionId: L.sessionId, items: [L.grow("m-last", by: "more text ", in: model)], reset: false)
        let after = views()
        let changed = zip(before, after).filter { $0 != $1 }.map(\.1.row.id)
        #expect(changed == ["m-last"])
        #expect(before.map(\.row.id) == after.map(\.row.id))
    }

    @Test func aRowViewComparesOnlyWhatItDraws() {
        let rows = F.rows(F.toolHeavy)
        let user = rows[0], assistant = rows[1], tools = rows[2]
        let known = ["/studio/a.png": AttachmentSamples.uploaded]
        // A strip another row opened, the sent attachments and the toggle leave a reply alone.
        #expect(TimelineRowView(row: assistant) == TimelineRowView(
            row: assistant, attachments: known, expansion: .expanded, onToggleStrip: { _ in },
            userRowActions: UserRowActions(rewindFiles: { _ in }, fork: { _ in }, rewindConversation: { _ in })))
        #expect(TimelineRowView(row: assistant) != TimelineRowView(row: assistant, agentName: "Codex"))
        // A tool row follows its own strip.
        #expect(TimelineRowView(row: tools) != TimelineRowView(row: tools, expansion: .expanded))
        #expect(TimelineRowView(row: tools) != TimelineRowView(row: tools, onToggleStrip: { _ in }))
        #expect(TimelineRowView(row: tools) == TimelineRowView(row: tools, attachments: known))
        let opened = StripExpansion.collapsed.toggling("another-strip")
        #expect(TimelineRowView(row: tools) == TimelineRowView(row: tools, expansion: opened))
        // A user row follows the attachments and whether it has a menu.
        #expect(TimelineRowView(row: user) != TimelineRowView(row: user, attachments: known))
        #expect(TimelineRowView(row: user) == TimelineRowView(row: user, expansion: .expanded))
        #expect(TimelineRowView(row: user) != TimelineRowView(
            row: user, userRowActions: UserRowActions(rewindFiles: { _ in }, fork: { _ in }, rewindConversation: { _ in })))
        #expect(TimelineRowView(row: user).agentName == "Claude")
    }

    /// A bubble drawn again formats its date once.
    @Test func aTooltipsDateIsFormattedOnce() {
        let date = Date(timeIntervalSince1970: 1_800_000_123)
        let text = BubbleText.timestamp(date)
        #expect(text == date.formatted(date: .abbreviated, time: .shortened))
        let held = BubbleText.timestampCount
        #expect(BubbleText.timestamp(date) == text)
        #expect(BubbleText.timestampCount == held)
        // Bounded: full, it starts over.
        for offset in 0...BubbleText.timestampsKept {
            _ = BubbleText.timestamp(date.addingTimeInterval(TimeInterval(offset + 1)))
        }
        #expect(BubbleText.timestampCount <= BubbleText.timestampsKept)
    }

    // MARK: Markdown

    /// The conversation's own path: a reply that grows is parsed from its last closed
    /// block, and nothing but its final text reaches the finished entries.
    @Test func aGrowingRowNeverFillsTheFinishedEntries() {
        let cache = MarkdownCache(streamCapacity: 2)
        var text = L.opening
        let first = cache.rendering(for: text, row: "m-1")
        #expect(first.blocks == MarkdownRenderer.render(text))
        #expect(first.closedCount == 4)
        for frame in 0..<120 {
            text += L.delta(frame)
            let rendering = cache.rendering(for: text, row: "m-1")
            #expect(rendering.generation == first.generation)
            #expect(rendering.closedCount == 4)
        }
        #expect(cache.rendering(for: text, row: "m-1").blocks == MarkdownRenderer.render(text))
        // The closed blocks are one array, shared by every rendering: none was copied.
        let last = cache.rendering(for: text + " and on", row: "m-1")
        #expect(first.closed.withUnsafeBufferPointer { $0.baseAddress } == last.closed.withUnsafeBufferPointer { $0.baseAddress })
        text += " and on"
        #expect(cache.count == 0)
        #expect(cache.streamCount == 1)
        // Two more rows push it out: its final blocks become a finished entry.
        _ = cache.rendering(for: "second", row: "m-2")
        _ = cache.rendering(for: "third", row: "m-3")
        #expect(cache.streamCount == 2)
        #expect(cache.count == 1)
        #expect(cache.bytes == text.utf8.count)
        // Drawn again (scrolled back into view): found as finished text, not parsed.
        let again = cache.rendering(for: text, row: "m-1")
        #expect(again.blocks == MarkdownRenderer.render(text))
        #expect(again.generation == nil && again.closedCount == 0)
        #expect(cache.streamCount == 2)
    }

    @Test func finishedEntriesAreBoundedByCountAndBytes() {
        let renders = Counter()
        let cache = MarkdownCache(capacity: 3, byteCapacity: 10) { source in
            renders.bump()
            return [.code(language: nil, text: source)]
        }
        #expect(cache.capacity == 3 && cache.byteCapacity == 10 && cache.streamCapacity == MarkdownCache.defaultStreamCapacity)
        _ = cache.blocks(for: "aaaa")
        _ = cache.blocks(for: "bbbb")
        #expect(cache.count == 2 && cache.bytes == 8)
        // Twelve bytes: the least recently used entry goes.
        _ = cache.blocks(for: "cccc")
        #expect(cache.count == 2 && cache.bytes == 8)
        _ = cache.blocks(for: "bbbb")
        #expect(renders.value == 3)
        _ = cache.blocks(for: "aaaa")
        #expect(renders.value == 4)
        // One entry over the byte limit by itself still stays: the newest always does.
        _ = cache.blocks(for: String(repeating: "z", count: 40))
        #expect(cache.count == 1 && cache.bytes == 40)
        let small = MarkdownCache(capacity: 0, byteCapacity: -1, streamCapacity: 0)
        #expect(small.capacity == 1 && small.byteCapacity == 0 && small.streamCapacity == 1)
        _ = small.blocks(for: "one")
        _ = small.blocks(for: "two")
        #expect(small.count == 1)
    }

    /// A row leaving the rows held, whose text is already a finished entry, replaces it.
    @Test func aRowLeavingReplacesTheEntryOfTheSameText() {
        let cache = MarkdownCache(streamCapacity: 1)
        _ = cache.rendering(for: "same text", row: "m-1")
        #expect(cache.blocks(for: "same text") == MarkdownRenderer.render("same text"))
        #expect(cache.count == 1)
        _ = cache.rendering(for: "other", row: "m-2")
        #expect(cache.count == 1 && cache.bytes == "same text".utf8.count)
        #expect(cache.streamCount == 1)
    }

    @Test func aClosedBlockViewIsEqualWithoutReadingItsText() {
        let writer = PasteboardWriter { _ in }
        let stamp = MarkdownBlockStamp(generation: 7, index: 0)
        let one = MarkdownBlock.paragraph(AttributedString("one"))
        let other = MarkdownBlock.paragraph(AttributedString("other"))
        // The stamp names the block: the content is not looked at.
        #expect(MarkdownBlockView(block: one, pasteboard: writer, stamp: stamp)
            == MarkdownBlockView(block: other, pasteboard: writer, stamp: stamp))
        #expect(MarkdownBlockView(block: one, pasteboard: writer, stamp: stamp)
            != MarkdownBlockView(block: other, pasteboard: writer, stamp: MarkdownBlockStamp(generation: 8, index: 0)))
        // An open block, or one of finished text, is compared by what it shows.
        #expect(MarkdownBlockView(block: one, pasteboard: writer) == MarkdownBlockView(block: one, pasteboard: writer))
        #expect(MarkdownBlockView(block: one, pasteboard: writer) != MarkdownBlockView(block: other, pasteboard: writer))
        #expect(MarkdownBlockView(block: one, pasteboard: writer, stamp: stamp)
            == MarkdownBlockView(block: one, pasteboard: writer))
    }

    @Test func onlyClosedBlocksOfANamedRenderingAreStamped() throws {
        let cache = MarkdownCache()
        let view = MarkdownBlocksView(markdown: L.opening, row: "m-1", cache: cache)
        let rendering = view.rendering
        #expect(view.blocks.count == 5)
        let generation = try #require(rendering.generation)
        #expect(MarkdownBlocksView.stamp(of: rendering, at: 3) == MarkdownBlockStamp(generation: generation, index: 3))
        #expect(MarkdownBlocksView.stamp(of: rendering, at: 4) == nil)
        #expect(MarkdownBlocksView.stamp(of: MarkdownRendering(closed: view.blocks, open: [], generation: nil), at: 0) == nil)
        #expect(rendering.count == 5 && rendering.closedCount == 4)
        #expect((0..<5).map(rendering.block(at:)) == view.blocks)
        #expect(MarkdownBlocksView(blocks: [.rule]).rendering.generation == nil)
    }

    // MARK: Motion and scrolling

    /// Spec §8a.5: streamed text is never animated, whatever animation the row arrives in.
    @Test func streamedTextHasNoImplicitAnimation() {
        var transaction = Transaction(animation: Motion.card)
        #expect(transaction.animation != nil)
        MarkdownBlocksView.still(&transaction)
        #expect(transaction.animation == nil)
    }

    /// Audit F4: only a following list holds on to its bottom when its content grows.
    @Test func aReadingUsersListIsNotAnchoredToItsBottom() {
        #expect(ConversationList.sizeChangeAnchor(isFollowing: true) == .bottom)
        #expect(ConversationList.sizeChangeAnchor(isFollowing: false) == nil)
    }

    @Test func theChipsWaitForTextThatRests() async {
        #expect(await SettledMentions.rested("done", for: .zero) == "done")
        let waiting = Task { await SettledMentions.rested("never", for: .seconds(3_600)) }
        waiting.cancel()
        #expect(await waiting.value == nil)
        await SettledMentions(text: "a reply", delay: .zero).settle()
        #expect(SettledMentions(text: "a reply").delay == SettledMentions.defaultDelay)
    }

    // MARK: Measuring

    @Test func finishedRowsAreMeasuredOnce() {
        var cache = RowHeightCache()
        for _ in 0..<50 { #expect(cache.height(for: "r1", width: 600, revision: 1) { 44 } == 44) }
        #expect(cache.measurements == 1)
        // A new width measures again.
        #expect(cache.height(for: "r1", width: 700, revision: 1) { 40 } == 40)
        #expect(cache.measurements == 2)
        // So does new content.
        #expect(cache.height(for: "r1", width: 700, revision: 2) { 60 } == 60)
        #expect(cache.measurements == 3)
        #expect(cache.count == 1)
    }

    @Test func theHeightCacheIsBounded() {
        var cache = RowHeightCache(capacity: 2)
        _ = cache.height(for: "a", width: 100, revision: 0) { 1 }
        _ = cache.height(for: "b", width: 100, revision: 0) { 2 }
        _ = cache.height(for: "a", width: 100, revision: 0) { 9 }
        _ = cache.height(for: "c", width: 100, revision: 0) { 3 }
        #expect(cache.count == 2)
        // "b" was used longest ago: it is measured again, "a" is not.
        #expect(cache.height(for: "a", width: 100, revision: 0) { 9 } == 1)
        #expect(cache.height(for: "b", width: 100, revision: 0) { 7 } == 7)
        cache.removeAll()
        #expect(cache.count == 0 && cache.measurements == 4)
        #expect(RowHeightCache(capacity: 0).capacity == 1)
    }

    /// One layout pass asks for a bubble's size twice (to size the column, then to place
    /// it): the second answer comes from the cache.
    @Test func aBubbleIsMeasuredOncePerWidth() {
        var cache = RowHeightCache(capacity: BubbleColumn.widthsKept)
        var offers: [CGFloat?] = []
        func fit(_ width: CGFloat) -> CGSize {
            BubbleColumn.fitted(0, width: width, cache: &cache) { offer in
                offers.append(offer.width)
                return CGSize(width: 300, height: 80)
            }
        }
        #expect(fit(468) == CGSize(width: 300, height: 80))
        #expect(fit(468) == CGSize(width: 300, height: 80))
        #expect(cache.measurements == 1)
        #expect(fit(520).height == 80)
        #expect(fit(468).height == 80)
        #expect(cache.measurements == 2)
        #expect(offers == [468, 520])
    }
}

/// Counts from a `@Sendable` closure.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func bump() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}

/// Nested calls: counted as steps, bounded per parent (brief U8).
@MainActor
struct NestedCallBoundTests {
    typealias F = TimelineFixtures

    static func call(_ id: String, parent: String? = nil, status: ToolCall.Status = .succeeded, edit: Bool = false) -> ToolCall {
        ToolCall(
            toolUseId: id, name: edit ? "Edit" : "Read", summary: "file.swift", status: status,
            filePath: edit ? "Sources/\(id).swift" : nil, linesAdded: edit ? 3 : nil, linesRemoved: edit ? 1 : nil,
            parentToolUseId: parent)
    }

    @Test func nestedCallsCountAsSteps() {
        let task = ToolCallRow(Self.call("task"), children: [
            ToolCallRow(Self.call("c1", parent: "task", status: .running)),
            ToolCallRow(Self.call("c2", parent: "task", status: .failed)),
            ToolCallRow(Self.call("c3", parent: "task", edit: true)),
        ], hiddenChildren: 4)
        #expect(task.stepCount == 8)
        let summary = ToolStepsSummary([task, ToolCallRow(Self.call("read"))])
        #expect(summary.steps == 9)
        #expect(summary.isRunning)
        #expect(summary.failed == 1)
        #expect(summary.edits == ToolStepsSummary.Edits(added: 3, removed: 1, files: 1))
        #expect(summary.text == "Working · 9 steps · 1 failed · +3 −1 in 1 file")
        #expect(ToolText.stripLabel([task, ToolCallRow(Self.call("read"))])
            == "Ran 9 tools: Read file.swift, succeeded; Read file.swift, succeeded; 7 more under them")
        #expect(ToolText.stripLabel([ToolCallRow(Self.call("read"))]) == "Ran 1 tool: Read file.swift, succeeded")
        #expect(ToolCallRow(Self.call("x"), hiddenChildren: -3).hiddenChildren == 0)
    }

    @Test func aCallKeepsABoundedNumberOfCallsUnderIt() throws {
        let limit = TimelineStore.Limits.childrenPerCall, trimmed = TimelineStore.Limits.childrenTrimmed
        let store = TimelineStore(sessionId: "s")
        func task() throws -> ToolCallRow {
            guard case .tools(_, let calls) = store.visibleRows.first else { throw Missing() }
            return calls[0]
        }
        store.merge([F.tool("task", 0, Self.call("task", status: .running))])
        store.merge((0..<limit + 25).map { F.tool("c-\($0)", 1, Self.call("child-\($0)", parent: "task", status: .running)) })
        // The newest stay; the oldest are counted.
        #expect(try task().children.count == limit - trimmed + 25)
        #expect(try task().children.first?.id == "child-\(trimmed)")
        #expect(try task().children.last?.id == "child-\(limit + 24)")
        #expect(try task().hiddenChildren == trimmed)
        #expect(ToolStepsSummary([try task()]).steps == limit + 26)
        // One more call under it rebuilds that one row.
        store.merge([F.tool("c-late", 2, Self.call("child-late", parent: "task"))])
        #expect(store.lastBuiltRowIds == ["task"])
        // A kept call's result lands on it, wherever it moved to.
        store.merge([F.tool("c-\(limit)", 3, Self.call("child-\(limit)", parent: "task", status: .failed))])
        #expect(try task().children.first { $0.id == "child-\(limit)" }?.status == .failed)
        #expect(try task().children.filter { $0.status == .failed }.count == 1)
        // A forgotten call's result is ignored: no row of its own, no second count.
        store.merge([F.tool("c-3", 3, Self.call("child-3", parent: "task"))])
        #expect(store.rowCount == 1)
        #expect(try task().hiddenChildren == trimmed)
        // The parent finishing keeps its children and its count.
        store.merge([F.tool("task", 4, Self.call("task"))])
        #expect(try task().status == .succeeded)
        #expect(try task().stepCount == limit + 27)
        // So does a rebuild of the rows (a row that changes shape).
        store.merge([F.assistant("m", 5, "text"), F.tool("m", 5, Self.call("m"))])
        #expect(try task().children.count == limit - trimmed + 26)
        #expect(try task().hiddenChildren == trimmed)
        #expect(store.rowCount == 1)
    }

    /// Finished calls are forgotten before running ones, and a forgotten failure still counts.
    @Test func runningCallsAreForgottenLastAndFailuresStayCounted() throws {
        let limit = TimelineStore.Limits.childrenPerCall, trimmed = TimelineStore.Limits.childrenTrimmed
        let store = TimelineStore(sessionId: "s")
        func status(_ index: Int) -> ToolCall.Status {
            index < 10 ? .running : (index < 13 ? .failed : .succeeded)
        }
        store.merge([F.tool("task", 0, Self.call("task", status: .running))])
        store.merge((0..<limit).map { F.tool("c-\($0)", 1, Self.call("child-\($0)", parent: "task", status: status($0))) })
        guard case .tools(_, let calls) = store.visibleRows.first else { throw Missing() }
        let task = calls[0]
        // The ten oldest still run: they stay. The fifty oldest finished ones went, three failed.
        #expect(task.children.prefix(10).map(\.id) == (0..<10).map { "child-\($0)" })
        #expect(task.children[10].id == "child-\(10 + trimmed)")
        #expect(task.children.count == limit - trimmed)
        #expect(task.hiddenChildren == trimmed && task.hiddenFailed == 3)
        let summary = ToolStepsSummary(calls)
        #expect(summary.failed == 3)
        #expect(summary.isRunning)
        #expect(summary.steps == limit + 1)
        // A running call that stayed gets its result where it now is.
        store.merge([F.tool("c-9", 2, Self.call("child-9", parent: "task", status: .failed))])
        guard case .tools(_, let after) = store.visibleRows.first else { throw Missing() }
        #expect(after[0].children[9].status == .failed)
        #expect(ToolStepsSummary(after).failed == 4)
        // The count of failures never exceeds the count forgotten.
        #expect(ToolCallRow(Self.call("x"), hiddenChildren: 2, hiddenFailed: 9).hiddenFailed == 2)
        #expect(ToolCallRow(Self.call("x"), hiddenChildren: 2, hiddenFailed: -1).hiddenFailed == 0)
    }

    struct Missing: Error {}

    @Test func theStripShowsTheNewestStepsOrAllThatAreKept() {
        let children = (0..<40).map { ToolCallRow(Self.call("c\($0)", parent: "p")) }
        let parent = ToolCallRow(Self.call("p"), children: children, hiddenChildren: 10)
        #expect(ToolStrip.shownChildren(parent, showsAll: false).map(\.id) == children.suffix(ToolStrip.childLimit).map(\.id))
        #expect(ToolStrip.shownChildren(parent, showsAll: true).count == 40)
        let steps = NestedToolSteps(parent: parent, highlightsFailures: true)
        steps.toggle()
        #expect(renders(steps))
        #expect(renders(steps.content(showsAll: true)))
        let few = NestedToolSteps(parent: ToolCallRow(Self.call("q"), children: Array(children.prefix(3))), highlightsFailures: false)
        #expect(renders(few.content(showsAll: true)))
        #expect(renders(ToolStrip(calls: [parent, ToolCallRow(Self.call("flat"))], highlightsFailures: false)))
    }

    func renders(_ view: some View) -> Bool {
        renderPNG(NSHostingController(rootView: view), size: CGSize(width: 600, height: 400)) != nil
    }
}
