import MCProtocol
import SwiftUI

/// The open session's inspector (SES1): a column beside the conversation, or over its
/// trailing edge on a narrow session, with what the session has besides its conversation.
/// Each part folds away with its header (`InspectorSection`): the agents and background
/// work, the plan, the changes, the artifacts, the ports, the context and usage, and the MCP
/// servers. Every part draws what the existing models hold, with the existing rows.
///
/// Nothing here takes the keyboard (like the notices): the composer or the conversation keeps
/// it whatever the inspector does, so hiding the inspector never leaves the keyboard nowhere.
/// Each part is its own view, so a change in one (a streamed piece for the agents, the clock)
/// redraws only that part.
struct SessionInspector: View {
    let model: AppModel
    let session: SessionRowModel
    let isLocal: Bool
    /// Shown over the conversation: it has a close button.
    var isOverlay = false

    static let title = "Inspector"

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    sections
                }
                .padding(.horizontal, Metrics.sm)
                .padding(.bottom, Metrics.md)
            }
            .scrollIndicators(.never)
        }
        .frame(width: SessionInspectorLayout.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail,
            floating: isOverlay)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: Self.title))
    }

    private var header: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: Self.title)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
            Spacer(minLength: Metrics.sm)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(IconButtonStyle(isOn: false))
            .focusable(false)
            .help("Hide the inspector (⌃⌘I)")
            .accessibilityLabel(Text(verbatim: "Hide the inspector"))
        }
        .padding(.leading, Metrics.md)
        .padding(.trailing, Metrics.sm)
        .padding(.vertical, Metrics.sm)
    }

    @ViewBuilder private var sections: some View {
        let store = model.sessionInspector
        let id = session.id
        InspectorAgentsSection(model: model, session: session, store: store)
        InspectorPlanSection(timeline: model.timelines[id], store: store)
        InspectorChangesSection(model: model, session: session, store: store)
        InspectorArtifactsSection(model: model, session: session, isLocal: isLocal, store: store)
        InspectorPortsSection(ports: model.ports, sessionId: id, store: store)
        InspectorUsageSection(model: model, session: session, store: store)
        InspectorMcpSection(model: model, session: session, store: store)
    }

    func close() {
        if isOverlay {
            model.closeInspectorOverlay()
        } else {
            model.toggleInspector()
        }
    }
}

/// One part of the inspector: a header that folds it away (with a count when there is one)
/// and its content.
struct InspectorSectionView<Content: View>: View {
    let section: InspectorSection
    let store: SessionInspectorStore
    /// "3", "2 running"…; nil for none.
    var count: String?
    @ViewBuilder let content: Content

    var body: some View {
        let isCollapsed = store.isCollapsed(section)
        VStack(alignment: .leading, spacing: Metrics.xs) {
            Button(action: toggle) {
                HStack(spacing: Metrics.sm) {
                    Image(systemName: section.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.textTertiary)
                        .frame(width: 16)
                    Text(verbatim: section.title)
                        .font(Typography.secondary.weight(.semibold))
                        .foregroundStyle(Palette.textPrimary)
                    if let count {
                        Text(verbatim: count)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textTertiary)
                }
                .padding(.horizontal, Metrics.xs)
                .padding(.vertical, Metrics.xs)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityLabel(Text(verbatim: section.title))
            .accessibilityValue(Text(verbatim: isCollapsed ? "collapsed" : "expanded"))
            .accessibilityAddTraits(.isHeader)
            if !isCollapsed {
                content
                    .padding(.horizontal, Metrics.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, Metrics.xxs)
    }

    func toggle() {
        store.toggle(section)
    }
}

/// A quiet line in a part with nothing to show, or a short note under its rows.
struct InspectorNote: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(Typography.small)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A part's link to the fuller view: "Review changes", "MCP servers…".
struct InspectorLink: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}
