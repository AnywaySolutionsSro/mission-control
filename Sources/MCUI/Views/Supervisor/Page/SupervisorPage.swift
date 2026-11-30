import MCProtocol
import SwiftUI

/// The Supervisor page's layout numbers: the thread's and the feed's widths, and when the
/// feed has a column of its own.
enum SupervisorPageLayout {
    /// The thread: the panel's own width, docked.
    static let threadWidth: CGFloat = 380
    static let feedWidth: CGFloat = 360
    /// The goals or memory column, at its narrowest.
    static let minMainWidth: CGFloat = 420
    /// From this width of the page on (a Studio's window) the feed is a third column; under
    /// it (a laptop's) it sits under the goals.
    static let minWidthForThreeColumns = minMainWidth + threadWidth + feedWidth + 4 * Metrics.lg

    static func hasFeedColumn(width: CGFloat) -> Bool {
        width >= minWidthForThreeColumns
    }
}

/// The Supervisor page (⌘4, spec §8.1): every project's goals and plans, or its memory, then
/// the global thread (the ⌘J panel, docked here) and the initiative feed. Choosing the page
/// puts the keyboard in the thread's composer; nothing on it takes the keyboard by itself.
struct SupervisorPage: View {
    let model: AppModel

    var body: some View {
        GeometryReader { proxy in
            SupervisorPageColumns(model: model, hasFeedColumn: SupervisorPageLayout.hasFeedColumn(width: proxy.size.width))
        }
    }
}

/// The page's header: its title, what the board holds, and the Goals / Memory switch.
struct SupervisorPageHeader: View {
    let model: AppModel

    var body: some View {
        AreaHeader(model: model, title: "Supervisor") {
            if model.hostServesAssistant {
                // Short, and one line at a laptop's width too, within the column.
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
        }
    }

    static func subtitle(_ model: AppModel) -> String {
        guard model.hostServesAssistant else { return "Goals and memory need a newer Octopod on the Studio." }
        let open = model.board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }.count
        return AppModel.goalCount(open) + " · all projects"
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
