import MCProtocol
import SwiftUI

/// The inspector's Agents part: each subagent and background task with its state (the
/// Agents view's rows), and, for an idle session with work in the background, that the agent
/// continues when it ends, with Stop on each task (`BackgroundWorkView`). A row or "Agents
/// view" opens the Agents view (⌘⇧A).
struct InspectorAgentsSection: View {
    let model: AppModel
    let session: SessionRowModel
    let store: SessionInspectorStore
    /// The background tasks' list is open (its Hide and Show).
    @State private var showsTasks = true

    static let empty = "No subagents or background tasks."

    var body: some View {
        let rows = model.agentRows(for: session.id).filter { $0.kind != .main }
        let running = rows.filter(\.isRunning).count
        InspectorSectionView(section: .agents, store: store, count: Self.count(rows: rows.count, running: running)) {
            if rows.isEmpty {
                InspectorNote(text: Self.empty)
            }
            ForEach(rows) { row in
                AgentRowView(row: row, isSelected: false, now: model.now, onOpen: open)
            }
            if session.showsBackground {
                BackgroundWorkView(
                    tasks: session.backgroundTasks, agent: session.agent, isExpanded: showsTasks,
                    onToggle: toggleTasks, onStop: stopTask)
            }
            InspectorLink(title: "Agents view (⌘⇧A)", symbol: "person.2", action: openAgents)
        }
    }

    /// "2 running", "3", or nil for none.
    static func count(rows: Int, running: Int) -> String? {
        guard rows > 0 else { return nil }
        return running > 0 ? "\(running) running" : "\(rows)"
    }

    func open(_ row: AgentRow) {
        openAgents()
    }

    func openAgents() {
        if model.agentsView.open == nil {
            model.toggleAgents()
        }
    }

    func toggleTasks() {
        showsTasks.toggle()
    }

    func stopTask(_ taskId: String) {
        model.stopBackgroundTask(taskId, sessionId: session.id)
    }
}

/// The inspector's Plan part, while the agent has a plan: how far it is and each step.
struct InspectorPlanSection: View {
    let timeline: TimelineStore?
    let store: SessionInspectorStore

    /// Each step with a stable id: its title, numbered when the title repeats ("Test",
    /// "Test#2"). A step keeps its id when its state changes or a step is added elsewhere,
    /// so its chip is updated in place rather than rebuilt.
    static func keyed(_ steps: [PlanStep]) -> [(id: String, step: PlanStep)] {
        var seen: [String: Int] = [:]
        return steps.map { step in
            let count = (seen[step.title] ?? 0) + 1
            seen[step.title] = count
            return (count == 1 ? step.title : step.title + "#\(count)", step)
        }
    }

    var body: some View {
        let now = timeline?.now ?? NowModel(plan: nil)
        if !now.steps.isEmpty {
            InspectorSectionView(section: .plan, store: store, count: "\(now.doneCount) of \(now.total) done") {
                ForEach(Self.keyed(now.steps), id: \.id) { entry in
                    NowStepChip(step: entry.step)
                }
            }
        }
    }
}

/// The inspector's Changes part: the branch (the Git chip) and how many files changed, with
/// Review changes.
struct InspectorChangesSection: View {
    let model: AppModel
    let session: SessionRowModel
    let store: SessionInspectorStore

    var body: some View {
        let count = model.changeCounts[session.id]
        InspectorSectionView(section: .changes, store: store, count: count.map { "\($0)" }) {
            SessionGitChipFace(model: model, sessionId: session.id, projectPath: session.projectPath)
            InspectorNote(text: Self.text(count: count))
            InspectorLink(title: model.reviewButtonTitle(sessionId: session.id), symbol: "doc.text.magnifyingglass", action: review)
        }
    }

    /// "4 files changed", "No changes", or "Not counted yet".
    static func text(count: Int?) -> String {
        switch count {
        case nil: "Not counted yet."
        case 0?: "No changed files."
        case 1?: "1 file changed."
        case let count?: "\(count) files changed."
        }
    }

    func review() {
        model.openReview(sessionId: session.id)
    }
}

/// The inspector's Artifacts part: the session's listed files with Preview and Download
/// (`ArtifactChip`), in the listing's order, at most `shown` of them; "All artifacts…" opens the
/// Artifacts sheet. The session is listed when the part first shows.
struct InspectorArtifactsSection: View {
    let model: AppModel
    let session: SessionRowModel
    let isLocal: Bool
    let store: SessionInspectorStore
    @State private var isShowingAll = false

    static let shown = 8
    static let empty = "No files yet."

    var body: some View {
        let items = model.artifacts.listings[session.id] ?? []
        InspectorSectionView(section: .artifacts, store: store, count: items.isEmpty ? nil : "\(items.count)") {
            if items.isEmpty {
                InspectorNote(text: Self.empty)
            }
            let context = ArtifactMentionContext(model: model.artifacts, sessionId: session.id, isLocal: isLocal)
            ForEach(items.prefix(Self.shown)) { item in
                ArtifactChip(context: context, artifact: item)
            }
            InspectorLink(title: "All artifacts…", symbol: "shippingbox", action: showAll)
        }
        .onAppear(perform: list)
        .sheet(isPresented: $isShowingAll, content: sheet)
    }

    func list() {
        if model.artifacts.listings[session.id] == nil {
            model.artifacts.refresh(sessionId: session.id)
        }
    }

    func showAll() {
        isShowingAll = true
    }

    func sheet() -> ArtifactsPanel {
        ArtifactsPanel(
            model: model.artifacts, sessionId: session.id, projectName: session.projectName, isLocal: isLocal,
            now: model.now, onClose: closeAll)
    }

    func closeAll() {
        isShowingAll = false
    }
}

/// The inspector's Ports part: the dev servers the session listens on, with Open and Stop
/// (`PortRow`). They are watched while the part is on screen. A failed forward's problem
/// shows in the Ports popover (the "…" menu), not here.
struct InspectorPortsSection: View {
    let ports: PortsModel
    let sessionId: String
    let store: SessionInspectorStore

    var body: some View {
        let list = ports.ports(for: [sessionId])
        InspectorSectionView(section: .ports, store: store, count: list.isEmpty ? nil : "\(list.count)") {
            if !ports.hostSupportsPorts {
                InspectorNote(text: "Update Octopod on the Studio to see its ports.")
            } else if list.isEmpty {
                InspectorNote(text: "No dev servers are listening yet.")
            }
            ForEach(list) { port in
                PortRow(ports: ports, port: port, status: ports.status(of: port))
            }
        }
        .onAppear(perform: watch)
        .onDisappear(perform: unwatch)
    }

    func watch() {
        ports.watch([sessionId])
    }

    func unwatch() {
        ports.unwatch([sessionId])
    }
}
