import AppKit
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

struct ToolCallRowTests {
    static func call(_ item: TimelineItem) -> ToolCall {
        guard case .toolCall(let call) = item.kind else { fatalError("not a tool call: \(item.id)") }
        return call
    }

    @Test func copiesTheCallsFields() {
        let row = ToolCallRow(Self.call(TimelineFixtures.toolHeavy[4]))
        #expect(row.id == "toolu-edit")
        #expect(row.name == "Edit")
        #expect(row.summary == "components/Hero.vue")
        #expect(row.status == .succeeded)
        #expect(row.durationMs == 95)
        #expect(row.filePath == "components/Hero.vue")
        #expect(row.linesAdded == 12)
        #expect(row.linesRemoved == 4)
        #expect(row.detail == "-  <img :src=\"hero\">" + CardText.lineBreak + "+  <img :src=\"hero\" width=\"1200\" height=\"630\">")
        #expect(row.symbol == "pencil")
    }

    @Test func leavesMissingFieldsNil() {
        let row = ToolCallRow(TimelineFixtures.runningLint)
        #expect(row.detail == nil)
        #expect(row.durationMs == nil)
        #expect(row.filePath == nil)
        #expect(row.linesAdded == nil)
        #expect(row.linesRemoved == nil)
        #expect(row.status == .running)
    }

    @Test func sanitizesHostileText() {
        let row = ToolCallRow(Self.call(TimelineFixtures.hostile[2]))
        #expect(row.name == "Bash")
        #expect(row.summary == "rm -rf / second line")
        #expect(row.filePath == "/tmp/gnp.sh")
        let detail = try! #require(row.detail)
        #expect(!detail.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{2066}" })
        #expect(detail.contains("␛"))
        #expect(detail.contains(CardText.lineBreak))
        #expect(row.symbol == ToolCallRow.fallbackSymbol)
    }

    @Test func boundsEveryString() {
        let long = String(repeating: "x", count: 20_000)
        let row = ToolCallRow(ToolCall(
            toolUseId: "t", name: long, summary: long, detail: long, status: .succeeded,
            durationMs: -5, filePath: long, linesAdded: -1, linesRemoved: -2
        ))
        #expect(row.name.count == ToolCallRow.Limits.name)
        #expect(row.summary.count == ToolCallRow.Limits.summary)
        #expect(row.detail?.count == ToolCallRow.Limits.detail)
        #expect(row.filePath?.count == ToolCallRow.Limits.path)
        #expect(row.summary.hasSuffix("…"))
        #expect(row.durationMs == 0)
        #expect(row.linesAdded == 0)
        #expect(row.linesRemoved == 0)
    }

    @Test(arguments: [
        ("Bash", "terminal"), ("Read", "doc.text"),
        ("Edit", "pencil"), ("Write", "pencil"), ("MultiEdit", "pencil"), ("NotebookEdit", "pencil"),
        ("Grep", "magnifyingglass"), ("Glob", "magnifyingglass"),
        ("WebFetch", "globe"), ("WebSearch", "globe"),
        ("Task", "person.2"), ("Agent", "person.2"),
        ("mcp__unlighthouse__rescan", "puzzlepiece"), ("mcp__x", "puzzlepiece"),
        ("TodoWrite", "wrench.and.screwdriver"), ("", "wrench.and.screwdriver"), ("bash", "wrench.and.screwdriver"),
    ])
    func mapsToolNamesToSymbols(name: String, symbol: String) {
        #expect(ToolCallRow.symbol(for: name) == symbol)
        #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
    }
}

struct TimelineRowTests {
    @Test func idIsTheRowsFirstItem() {
        let date = TimelineFixtures.base
        let calls = [ToolCallRow(TimelineFixtures.runningLint)]
        #expect(TimelineRow.user(id: "u", at: date, text: "hi").id == "u")
        #expect(TimelineRow.assistant(id: "a", at: date, text: "hi").id == "a")
        #expect(TimelineRow.tools(id: "t-1", calls: calls).id == "t-1")
    }

    @Test func fixturesAreDeterministicAndUpdateTheRunningCall() {
        #expect(TimelineFixtures.long(count: 50) == TimelineFixtures.long(count: 50))
        #expect(TimelineFixtures.long(count: 5_000).count == 5_000)
        guard case .toolCall(let updated) = TimelineFixtures.updatedToolCall.kind else {
            Issue.record("updatedToolCall is not a tool call")
            return
        }
        #expect(updated.toolUseId == TimelineFixtures.runningLint.toolUseId)
        #expect(updated.status == .succeeded)
        #expect(TimelineFixtures.updatedToolCall.id == "t-6")
    }
}

struct NowModelTests {
    @Test func missingPlanIsEmpty() {
        let now = NowModel(plan: nil)
        #expect(now.steps.isEmpty)
        #expect(now.doneCount == 0)
        #expect(now.total == 0)
        #expect(now.activeTitle == nil)
        #expect(now.fraction == 0)
        #expect(NowModel(plan: []) == now)
    }

    @Test func countsProgressAndFindsTheActiveStep() {
        guard case .plan(let steps) = TimelineFixtures.withPlan[3].kind else {
            Issue.record("not a plan")
            return
        }
        let now = NowModel(plan: steps)
        #expect(now.total == 4)
        #expect(now.doneCount == 2)
        #expect(now.fraction == 0.5)
        #expect(now.activeTitle == "Fix layout shifts on /pricing")
    }

    @Test func allDoneHasNoActiveStep() {
        let now = NowModel(plan: [PlanStep(title: "a", state: .done), PlanStep(title: "b", state: .done)])
        #expect(now.fraction == 1)
        #expect(now.activeTitle == nil)
    }

    @Test func sanitizesStepTitles() {
        let long = String(repeating: "y", count: 500)
        let now = NowModel(plan: [
            PlanStep(title: "\u{1B}[31mFix\u{202E} it\u{200B}", state: .active),
            PlanStep(title: long, state: .pending),
        ])
        #expect(now.activeTitle == "Fix it")
        #expect(now.steps[0] == PlanStep(title: "Fix it", state: .active))
        #expect(now.steps[1].title.count == NowModel.titleLimit)
    }
}

@MainActor
struct LayersTests {
    @Test func reduceTransparencyMakesTheFillOpaque() {
        #expect(FlatLayer<Capsule>.fill(Layers.panel, reduceTransparency: false) == Layers.panel)
        #expect(FlatLayer<Capsule>.fill(Layers.panel, reduceTransparency: true) == Palette.surface)
    }

    @Test func onlyFloatingLayersCastAShadow() {
        #expect(FlatLayer<Capsule>.shadow(floating: true) == Layers.shadowColor)
        #expect(FlatLayer<Capsule>.shadow(floating: false) == .clear)
    }

    @Test func bubblesHaveATailOnTheSpeakersSide() {
        let user = BubbleShape.user().cornerRadii
        #expect(user.bottomTrailing == Metrics.bubbleTailRadius)
        #expect(user.bottomLeading == Metrics.panelRadius)
        #expect(user.topLeading == Metrics.panelRadius)
        #expect(user.topTrailing == Metrics.panelRadius)
        let assistant = BubbleShape.assistant().cornerRadii
        #expect(assistant.bottomLeading == Metrics.bubbleTailRadius)
        #expect(assistant.bottomTrailing == Metrics.panelRadius)
        #expect(assistant.topLeading == Metrics.panelRadius)
        #expect(assistant.topTrailing == Metrics.panelRadius)
        #expect(Metrics.layerRadius == 22)
    }

    @Test func flatLayersRender() {
        let view = HStack(spacing: 16) {
            Text("Rail").padding().flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius), fill: Layers.rail)
            Text("Now").padding().flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius), floating: true)
            Text("You").padding().flatLayer(BubbleShape.user(), fill: Palette.accentSoft)
            Text("Claude").padding().flatLayer(BubbleShape.assistant())
            Text("Needs you").padding().flatLayer(Capsule(), fill: Layers.waitingFill, stroke: Palette.signal.opacity(0.35))
        }
        .padding(24)
        .background(RadialGradient(colors: [Layers.glow, .clear], center: .top, startRadius: 0, endRadius: 520))
        .background(Palette.canvas)
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let controller = NSHostingController(rootView: view)
            controller.view.appearance = NSAppearance(named: appearance)
            #expect(renderPNG(controller, size: CGSize(width: 560, height: 120)) != nil)
        }
    }
}
