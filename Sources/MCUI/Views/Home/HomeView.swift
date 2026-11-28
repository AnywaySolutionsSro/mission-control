import SwiftUI

/// Home's layout numbers: the docked supervisor's width and when it fits.
enum HomeLayout {
    /// The docked supervisor panel (at least 340 pt).
    static let dockWidth: CGFloat = 360
    /// Under this window width the dock collapses to the right-edge tab (the ⌘J panel).
    static let minWindowWidthForDock: CGFloat = 1_100
    /// The same, measured on Home's own width: the window less the rail and its insets.
    static let minWidthForDock = minWindowWidthForDock - Metrics.sidebarRailWidth - 2 * Metrics.windowInset

    static func docks(width: CGFloat) -> Bool {
        width >= minWidthForDock
    }
}

/// Home (⌘0), the landing page: what needs you (answerable here), the numbers, sessions by
/// project, usage, projects and the link, with the supervisor docked on the right. In a
/// narrow window the dock collapses to the right-edge tab and the ⌘J panel.
///
/// Slots for what other packages add: `logo` draws a project's logo (nil: a monogram), and
/// `housekeeping` is a card shown beside the projects.
struct HomeView: View {
    let model: AppModel
    let hostLabel: String
    var logo: (String) -> Image? = { _ in nil }
    var housekeeping: AnyView?

    var body: some View {
        GeometryReader { proxy in
            let docked = HomeLayout.docks(width: proxy.size.width)
            HStack(spacing: 0) {
                HomeMain(model: model, hostLabel: hostLabel, logo: logo, housekeeping: housekeeping)
                if docked {
                    SupervisorPanel(model: model, panel: model.supervisorPanel, isDocked: true)
                        .frame(width: HomeLayout.dockWidth)
                        .padding(.vertical, Metrics.windowInset)
                        .padding(.trailing, Metrics.windowInset)
                }
            }
            .overlay(alignment: .trailing) {
                if !docked {
                    SupervisorPanelOverlay(model: model)
                }
            }
            .onChange(of: docked, initial: true) { _, fits in
                model.setHomeDockFits(fits)
            }
        }
    }
}

/// Home's scrolling column.
struct HomeMain: View {
    @Bindable var model: AppModel
    let hostLabel: String
    let logo: (String) -> Image?
    let housekeeping: AnyView?

    var body: some View {
        let home = model.home
        VStack(alignment: .leading, spacing: Metrics.xl) {
            AreaHeader(model: model, title: "Home") {
                InboxSubtitle(model: model)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.lg) {
                    HomeStatsRow(model: model, stats: home.stats, hostLabel: hostLabel)
                    HomeNeedsYou(model: model)
                    HStack(alignment: .top, spacing: Metrics.lg) {
                        HomeSessionsCard(model: model, groups: home.groups)
                        DashboardCard(title: "Usage", note: nil) {
                            MeterList(meters: home.usage)
                        }
                    }
                    HStack(alignment: .top, spacing: Metrics.lg) {
                        HomeProjectsCard(model: model, rows: home.projects, logo: logo)
                        if let housekeeping {
                            housekeeping
                        }
                    }
                }
                .padding(.bottom, Metrics.xl)
            }
            .scrollIndicators(.never)
        }
        .padding(.top, Metrics.contentInset)
        .padding(.horizontal, Metrics.contentInset)
    }
}
