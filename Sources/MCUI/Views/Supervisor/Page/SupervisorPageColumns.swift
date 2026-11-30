import MCProtocol
import SwiftUI

/// The page's columns under its header, left to right: goals or memory (narrow; hidden by its
/// button, ⌃⌘G, or a narrow page), the thread (the main column, never narrower than
/// `SupervisorPageLayout.chatMinWidth`) and the feed. A column the page has no room for shows
/// over the thread's edge while asked for, without moving the thread.
///
/// A column shows and hides with a short ease, not a spring; none under Reduce Motion. The
/// thread's text is laid out again on each frame of that move.
struct SupervisorPageColumns: View {
    typealias Layout = SupervisorPageLayout

    let model: AppModel
    let columns: SupervisorPageLayout.Columns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            SupervisorPageHeader(model: model, columns: columns)
                .padding(.top, Metrics.contentInset)
                .padding(.horizontal, Metrics.contentInset - Layout.inset)
            HStack(alignment: .top, spacing: Layout.gap) {
                if columns.goals == .column {
                    goalsColumn
                        .frame(width: Layout.goalsWidth)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                SupervisorPanel(model: model, panel: model.supervisorPanel, isDocked: true, maxContentWidth: Layout.messageMaxWidth)
                    .frame(minWidth: Layout.chatMinWidth, maxWidth: .infinity)
                if columns.feed == .column {
                    feedColumn
                        .frame(width: Layout.feedWidth)
                }
            }
            .overlay(alignment: .topLeading) {
                if columns.goals == .overlay {
                    goalsColumn
                        .padding(Metrics.md)
                        .frame(width: Layout.goalsWidth + 2 * Metrics.md)
                        .flatLayer(RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous), fill: Layers.sheet, floating: true)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topTrailing) {
                if columns.feed == .overlay {
                    feedColumn
                        .padding(Metrics.md)
                        .frame(width: Layout.feedWidth + 2 * Metrics.md)
                        .flatLayer(RoundedRectangle(cornerRadius: Metrics.panelRadius, style: .continuous), fill: Layers.sheet, floating: true)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .padding(.horizontal, Layout.inset)
        .padding(.bottom, Metrics.windowInset)
        .animation(Self.animation(reduceMotion: reduceMotion), value: Self.placements(columns))
    }

    /// The tabs, then goals or memory.
    private var goalsColumn: some View {
        VStack(alignment: .leading, spacing: Metrics.md) {
            if model.hostServesAssistant {
                SupervisorPageTabs(model: model)
            }
            ScrollView {
                main.padding(.bottom, Metrics.xl)
            }
            .scrollIndicators(.never)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var feedColumn: some View {
        ScrollView {
            SuggestionsFeed(model: model, store: model.suggestions)
                .padding(.bottom, Metrics.xl)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: .infinity, alignment: .top)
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
                PageCard(padding: Metrics.md) { BoardView(model: model, projectPath: nil, isCompact: true) }
            case .memory:
                PageCard(padding: Metrics.md) { MemoryView(model: model) }
            }
        }
    }

    /// What the animation follows: where the side columns are, never the page's width (a
    /// window being resized is not animated).
    static func placements(_ columns: SupervisorPageLayout.Columns) -> [SupervisorPageLayout.Placement] {
        [columns.goals, columns.feed]
    }

    /// A short ease with no bounce; none under Reduce Motion, where a column simply shows.
    static func animation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : columnEase
    }

    static let columnEase = Animation.easeInOut(duration: 0.2)

    static let olderHostText = "The Studio's Octopod has no goals board yet. Update it to plan goals and edit the Supervisor's memory here."
}

/// A flat card like the Dashboard's, for a column that draws its own header.
struct PageCard<Content: View>: View {
    var padding: CGFloat = Metrics.cardPadding
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(Palette.surface, in: shape)
            .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
    }
}
