import MCProtocol
import SwiftUI

/// The page's columns. Wide (a Studio's window): goals or memory · thread · feed. Narrower (a
/// laptop's): goals or memory with the feed under it · thread. The thread is the ⌘J panel's,
/// docked, at every width; the feed is G7's, embedded as it is.
struct SupervisorPageColumns: View {
    let model: AppModel
    let hasFeedColumn: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.lg) {
            VStack(alignment: .leading, spacing: Metrics.xl) {
                SupervisorPageHeader(model: model)
                if model.hostServesAssistant {
                    SupervisorPageTabs(model: model)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: Metrics.lg) {
                        main
                        if !hasFeedColumn {
                            feed
                        }
                    }
                    .padding(.bottom, Metrics.xl)
                }
                .scrollIndicators(.never)
            }
            .frame(minWidth: SupervisorPageLayout.minMainWidth, maxWidth: .infinity, alignment: .topLeading)
            .padding(.top, Metrics.contentInset)
            .padding(.leading, Metrics.contentInset)
            SupervisorPanel(model: model, panel: model.supervisorPanel, isDocked: true)
                .frame(width: SupervisorPageLayout.threadWidth)
                .padding(.vertical, Metrics.windowInset)
            if hasFeedColumn {
                ScrollView {
                    feed.padding(.top, Metrics.contentInset - Metrics.windowInset)
                }
                .scrollIndicators(.never)
                .frame(width: SupervisorPageLayout.feedWidth)
                .padding(.vertical, Metrics.windowInset)
            }
        }
        .padding(.trailing, Metrics.windowInset)
    }

    /// Goals or memory; neither without a host that serves the assistant.
    @ViewBuilder private var main: some View {
        if !model.hostServesAssistant {
            DashboardCard(title: "Goals", note: nil) {
                Text(verbatim: Self.olderHostText)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
            }
        } else {
            switch model.supervisorPage.tab {
            case .goals:
                PageCard { BoardView(model: model, projectPath: nil) }
            case .memory:
                PageCard { MemoryView(model: model) }
            }
        }
    }

    private var feed: some View {
        SuggestionsFeed(model: model, store: model.suggestions)
    }

    static let olderHostText = "The Studio's Octopod has no goals board yet. Update it to plan goals and edit the Supervisor's memory here."
}

/// A flat card like the Dashboard's, for a column that draws its own header.
struct PageCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        content
            .padding(Metrics.cardPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(Palette.surface, in: shape)
            .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
    }
}
