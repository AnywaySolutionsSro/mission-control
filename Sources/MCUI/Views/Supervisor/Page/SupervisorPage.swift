import MCProtocol
import SwiftUI

/// The Supervisor page (⌘4, spec §8.1, laid out by LAY1): the header across the page, then
/// goals or memory in a narrow column that can be hidden, the global thread (the ⌘J panel,
/// docked) as the main column, and the initiative feed. The columns follow the page's width
/// (`SupervisorPageLayout`). Choosing the page puts the keyboard in the thread's composer;
/// nothing on it takes the keyboard by itself.
///
/// The page itself wants the board while it shows, so the open goals it counts in its header
/// and sends as context are there with the goals column hidden too.
struct SupervisorPage: View {
    let model: AppModel

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            SupervisorPageColumns(
                model: model, columns: SupervisorPageLayout.columns(width: width, state: model.supervisorPage.columnsState),
                width: width)
                .onChange(of: width, initial: true) { _, width in model.supervisorPageResized(to: width) }
        }
        .onAppear { model.openBoard(projectPath: nil) }
        .onDisappear(perform: model.closeBoard)
    }
}

/// The page's header: its title, what the board holds, the column buttons, search and New
/// session.
struct SupervisorPageHeader: View {
    let model: AppModel
    let columns: SupervisorPageLayout.Columns

    var body: some View {
        AreaHeader(model: model, title: "Supervisor") {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.md) {
                if model.hostServesAssistant {
                    // Short, and one line at a laptop's width too.
                    Text(verbatim: Self.subtitle(model))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    // The older Studio's line wraps beside the search field, never pushing it out.
                    Text(verbatim: Self.subtitle(model))
                        .foregroundStyle(Palette.textSecondary)
                        .lineLimit(3)
                }
                SupervisorColumnToggles(model: model, columns: columns)
            }
        }
    }

    static func subtitle(_ model: AppModel) -> String {
        guard model.hostServesAssistant else { return "Goals and memory need a newer Octopod on the Studio." }
        let open = model.board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }.count
        return AppModel.goalCount(open) + " · all projects"
    }
}

/// The buttons that show or hide the goals column, and the feed when the page is too narrow
/// for its column. Each is outlined while its column shows. Its key from the catalog is on
/// the button while the page has room for the feed's column, and in its help always.
struct SupervisorColumnToggles: View {
    let model: AppModel
    let columns: SupervisorPageLayout.Columns

    var body: some View {
        HStack(spacing: Metrics.xs) {
            toggle(
                Self.goalsTitle(model), symbol: "sidebar.left", intent: .toggleGoalsColumn, isShown: columns.goals.isShown,
                action: toggleGoals)
            if columns.feed != .column {
                toggle("Suggestions", symbol: "sidebar.right", intent: .toggleFeedColumn, isShown: columns.feed.isShown, action: toggleFeed)
            }
        }
    }

    private func toggle(
        _ title: String, symbol: String, intent: KeyIntent, isShown: Bool, action: @escaping () -> Void
    ) -> some View {
        let key = ShortcutCatalog.hint(for: intent)
        return Button(action: action) {
            PillLabel(title: title, symbol: symbol, key: columns.feed == .column ? key : nil)
        }
        .buttonStyle(PillStyle(kind: isShown ? .outline : .quiet))
        .fixedSize()
        .help(Self.help(title, isShown: isShown, key: key))
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }

    /// The Goals (or Memory) button.
    func toggleGoals() {
        model.toggleGoalsColumn()
    }

    /// The Suggestions button.
    func toggleFeed() {
        model.toggleFeedColumn()
    }

    /// The first column's name: what its tab shows.
    static func goalsTitle(_ model: AppModel) -> String {
        model.hostServesAssistant ? model.supervisorPage.tab.title : "Goals"
    }

    static func help(_ title: String, isShown: Bool, key: String?) -> String {
        (isShown ? "Hide " : "Show ") + title + ShortcutCatalog.helpSuffix(key)
    }
}

/// Goals or Memory: two pills, the chosen one outlined.
struct SupervisorPageTabs: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: Metrics.xs) {
            ForEach(SupervisorPageTab.allCases) { tab in
                ChoiceButton(value: tab, choose: choose) {
                    PillLabel(title: tab.title, symbol: Self.symbol(tab), key: nil)
                }
                .buttonStyle(PillStyle(kind: model.supervisorPage.tab == tab ? .outline : .quiet))
                .accessibilityAddTraits(model.supervisorPage.tab == tab ? .isSelected : [])
            }
        }
    }

    func choose(_ tab: SupervisorPageTab) {
        model.chooseSupervisorTab(tab)
    }

    static func symbol(_ tab: SupervisorPageTab) -> String {
        switch tab {
        case .goals: "target"
        case .memory: "brain"
        }
    }
}
